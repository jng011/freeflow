import Foundation
import Synchronization
import llama
import os

/// Thin Swift wrapper over the vendored llama.cpp (Vendor/llama.cpp, CPU only: GGML_METAL=OFF, so nothing
/// ever touches the GPU, which iOS forbids in the background).
///
/// Not thread-safe: create, use and free it on one serial queue (`FFS1Mini` does). One generation at a time.
///
///     let model = try FFLlamaModel(path: url.path, options: .init())
///     let r = try model.generate(prompt: chatML, maxTokens: 64, abort: FFLlamaAbort(deadline: .now() + 3))
final class FFLlamaModel: @unchecked Sendable {
    struct Options: Sendable {
        /// CPU threads for prompt processing and generation.
        var threads: Int32 = 2
        /// Context window (prompt + output tokens).
        var contextTokens: UInt32 = 1024
        /// Repack weights into CPU-optimised layouts (faster matmul, but copies the weights into dirty
        /// memory instead of leaving them as clean mmap'd pages).
        var repackWeights = false
    }

    enum Failure: Error, CustomStringConvertible {
        case load(String), context, tokenize, tooLong(Int), decode(Int32), aborted

        var description: String {
            switch self {
            case .load(let path): return "could not load \(path)"
            case .context: return "could not create a context"
            case .tokenize: return "tokenization failed"
            case .tooLong(let n): return "prompt too long (\(n) tokens)"
            case .decode(let code): return "decode failed (\(code))"
            case .aborted: return "aborted"
            }
        }
    }

    struct Result: Sendable {
        var text: String
        var promptTokens: Int
        /// Prompt tokens that were already in the KV cache (shared prefix) and skipped.
        var cachedTokens: Int
        var generatedTokens: Int
        var promptMs: Double
        var generateMs: Double
        /// Stopped because the token budget ran out (not at the end-of-turn token).
        var hitLimit: Bool
    }

    private static let log = Logger(subsystem: "com.jaydenghiyam.FreeFlow", category: "Llama")
    private static let backend: Void = {
        llama_log_set({ level, text, _ in
            // Only errors reach the log; llama.cpp is very chatty at info level.
            guard level == GGML_LOG_LEVEL_ERROR, let text else { return }
            FFLlamaModel.log.error("llama: \(String(cString: text), privacy: .public)")
        }, nil)
        llama_backend_init()
    }()

    private let model: OpaquePointer
    private let context: OpaquePointer
    private let vocab: OpaquePointer
    private let sampler: UnsafeMutablePointer<llama_sampler>
    private let batch: OpaquePointer
    private let batchSize: Int
    let contextTokens: Int
    /// Tokens currently in the KV cache (sequence 0, positions 0..<count), for prefix reuse.
    private var cached: [llama_token] = []

    init(path: String, options: Options) throws {
        _ = Self.backend
        var mp = llama_model_default_params()
        mp.n_gpu_layers = 0
        mp.load_mode = LLAMA_LOAD_MODE_MMAP
        mp.use_extra_bufts = options.repackWeights
        guard let model = llama_model_load_from_file(path, mp) else { throw Failure.load(path) }
        var cp = llama_context_default_params()
        cp.n_ctx = options.contextTokens
        cp.n_batch = 512
        cp.n_ubatch = 512
        cp.n_threads = options.threads
        cp.n_threads_batch = options.threads
        cp.offload_kqv = false
        cp.op_offload = false
        cp.no_perf = true
        guard let context = llama_init_from_model(model, cp) else {
            llama_model_free(model)
            throw Failure.context
        }
        guard let batch = llama_batch_ext_init(context) else {
            llama_free(context)
            llama_model_free(model)
            throw Failure.context
        }
        let chain = llama_sampler_chain_init(llama_sampler_chain_default_params())!
        llama_sampler_chain_add(chain, llama_sampler_init_greedy())
        self.model = model
        self.context = context
        self.vocab = llama_model_get_vocab(model)
        self.sampler = chain
        self.batch = batch
        self.batchSize = Int(cp.n_batch)
        self.contextTokens = Int(llama_n_ctx(context))
    }

    deinit {
        llama_batch_ext_free(batch)
        llama_sampler_free(sampler)
        llama_free(context)
        llama_model_free(model)
    }

    func tokenize(_ text: String, special: Bool) throws -> [llama_token] {
        let utf8Count = Int32(text.utf8.count)
        var tokens = [llama_token](repeating: 0, count: Int(utf8Count) + 8)
        var n = llama_tokenize(vocab, text, utf8Count, &tokens, Int32(tokens.count), special, special)
        if n < 0 {
            tokens = [llama_token](repeating: 0, count: Int(-n))
            n = llama_tokenize(vocab, text, utf8Count, &tokens, Int32(tokens.count), special, special)
        }
        guard n >= 0 else { throw Failure.tokenize }
        return Array(tokens.prefix(Int(n)))
    }

    private func piece(_ token: llama_token) -> [UInt8] {
        var buffer = [CChar](repeating: 0, count: 64)
        var n = llama_token_to_piece(vocab, token, &buffer, Int32(buffer.count), 0, true)
        if n < 0 {
            buffer = [CChar](repeating: 0, count: Int(-n))
            n = llama_token_to_piece(vocab, token, &buffer, Int32(buffer.count), 0, true)
        }
        guard n > 0 else { return [] }
        return buffer.prefix(Int(n)).map { UInt8(bitPattern: $0) }
    }

    /// Feeds `tokens` at positions `start...`; logits only for the last one.
    private func feed(_ tokens: ArraySlice<llama_token>, from start: Int, abort: FFLlamaAbort) throws {
        var position = start
        var rest = tokens
        while !rest.isEmpty {
            let part = rest.prefix(batchSize)
            rest = rest.dropFirst(part.count)
            llama_batch_ext_clear(batch)
            var last: Int32 = -1
            for token in part {
                last = llama_batch_ext_add_token(batch, 0, token)
                guard last >= 0 else { throw Failure.decode(last) }
                var pos = llama_pos(position)
                _ = llama_batch_ext_set_pos(batch, last, &pos)
                position += 1
            }
            if rest.isEmpty { _ = llama_batch_ext_set_output_logits(batch, last, true) }
            let code = llama_process(context, LLAMA_PROCESS_TYPE_DECODE, batch)
            if code == 2 || abort.isAborted { throw Failure.aborted }
            guard code == 0 else { throw Failure.decode(code) }
        }
    }

    /// Greedy generation for a raw (already templated) prompt. Reuses the KV cache for the prompt prefix the
    /// last call had in common (the fixed system prompt), so only the new tokens are processed.
    /// Stops at an end-of-generation token, at any of `stops` in the text, after `maxTokens`, or on `abort`.
    func generate(prompt: String, maxTokens: Int, stops: [String] = [], abort: FFLlamaAbort) throws -> Result {
        let tokens = try tokenize(prompt, special: true)
        guard !tokens.isEmpty, tokens.count + maxTokens <= contextTokens else { throw Failure.tooLong(tokens.count) }
        let ctxPointer = Unmanaged.passUnretained(abort).toOpaque()
        llama_set_abort_callback(context, { data in
            guard let data else { return false }
            return Unmanaged<FFLlamaAbort>.fromOpaque(data).takeUnretainedValue().isAborted
        }, ctxPointer)
        defer { llama_set_abort_callback(context, nil, nil) }

        // Shared prefix with what is in the cache (always leave at least one token to process for logits).
        var common = 0
        while common < cached.count, common < tokens.count - 1, cached[common] == tokens[common] { common += 1 }
        let memory = llama_get_memory(context)
        if common == 0 {
            llama_memory_clear(memory, true)
        } else if !llama_memory_seq_rm(memory, 0, llama_pos(common), -1) {
            llama_memory_clear(memory, true)
            common = 0
        }
        cached = Array(tokens.prefix(common))

        let promptStart = DispatchTime.now().uptimeNanoseconds
        do {
            try feed(tokens[common...], from: common, abort: abort)
        } catch {
            cached = []
            llama_memory_clear(memory, true)
            throw error
        }
        cached = tokens
        let promptMs = Double(DispatchTime.now().uptimeNanoseconds - promptStart) / 1e6

        let genStart = DispatchTime.now().uptimeNanoseconds
        var bytes: [UInt8] = []
        var generated = 0
        var hitLimit = true
        let stopBytes = stops.map { Array($0.utf8) }
        while generated < maxTokens {
            if abort.isAborted { throw Failure.aborted }
            let token = llama_sampler_sample(sampler, context, -1)
            if llama_vocab_is_eog(vocab, token) {
                hitLimit = false
                break
            }
            bytes += piece(token)
            generated += 1
            if let stop = stopBytes.first(where: { bytes.ends(with: $0) }) {
                bytes.removeLast(stop.count)
                hitLimit = false
                break
            }
            do {
                try feed([token][...], from: cached.count, abort: abort)
            } catch {
                cached = []
                llama_memory_clear(memory, true)
                throw error
            }
            cached.append(token)
        }
        let genMs = Double(DispatchTime.now().uptimeNanoseconds - genStart) / 1e6
        return Result(
            text: String(decoding: bytes, as: UTF8.self), promptTokens: tokens.count, cachedTokens: common,
            generatedTokens: generated, promptMs: promptMs, generateMs: genMs, hitLimit: hitLimit)
    }
}

/// Abort flag + deadline for one generation, readable from llama.cpp's compute threads.
final class FFLlamaAbort: Sendable {
    private let flag = Atomic<Bool>(false)
    /// Uptime nanoseconds after which the generation stops; 0 = no deadline.
    private let deadline: UInt64

    init(deadline: DispatchTime? = nil) {
        self.deadline = deadline?.uptimeNanoseconds ?? 0
    }

    func abort() { flag.store(true, ordering: .relaxed) }

    var isAborted: Bool {
        if flag.load(ordering: .relaxed) { return true }
        return deadline != 0 && DispatchTime.now().uptimeNanoseconds > deadline
    }

    var hitDeadline: Bool { deadline != 0 && DispatchTime.now().uptimeNanoseconds > deadline }
}

extension Array where Element: Equatable {
    fileprivate func ends(with suffix: [Element]) -> Bool {
        suffix.count <= count && Array(self[(count - suffix.count)...]) == suffix
    }
}
