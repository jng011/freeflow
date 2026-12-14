import UIKit

/// Keyboard geometry (spec §1, §3, §4.1, §6.1). Portrait values are the spec's 402 pt measurements;
/// key widths scale with the usable width. Landscape is the spec's inferred 200 pt layout.
struct KBMetrics: Equatable {
    var width: CGFloat
    var insetLeft: CGFloat = 0
    var insetRight: CGFloat = 0
    var landscape = false

    static let portraitHeight: CGFloat = 270
    static let landscapeHeight: CGFloat = 200

    var height: CGFloat { landscape ? Self.landscapeHeight : Self.portraitHeight }
    var topBar: CGFloat { landscape ? 44 : 61 }
    var rowHeight: CGFloat { landscape ? 33 : 43 }
    var rowGap: CGFloat { landscape ? 7 : 11 }
    var slotCenterY: CGFloat { landscape ? 22 : 26 }
    var circle: CGFloat { landscape ? 38 : 46 }
    var waveCenterY: CGFloat { landscape ? 84 : 124 }
    var waveMaxHeight: CGFloat { landscape ? 56 : 80 }
    var line1Baseline: CGFloat { landscape ? 146 : 181 }
    var line2Baseline: CGFloat { landscape ? 165.5 : 200.5 }
    /// The stage tap area (spec 5.5: 220 × 130 centred on (201, 175)).
    var stageRect: CGRect {
        let h: CGFloat = landscape ? 110 : 130
        let cy: CGFloat = landscape ? 115 : 149
        return CGRect(x: width / 2 - 110, y: cy - h / 2, width: 220, height: h)
    }

    var contentWidth: CGFloat { max(200, width - insetLeft - insetRight) }
    var scale: CGFloat { contentWidth / 402 }
    var leftSlotCenterX: CGFloat { insetLeft + 35 }
    var rightSlotMaxX: CGFloat { width - insetRight - 12 }
    /// The space between the two corner slots (suggestion area, spec 5.9: x 61–339 at 402 pt).
    var suggestionArea: CGRect {
        CGRect(x: insetLeft + 61, y: slotCenterY - 18, width: max(0, contentWidth - 124), height: 36)
    }
    /// Divider x positions: thirds of the gap between the corner slots (154 / 247 at 402 pt).
    var dividerXs: (CGFloat, CGFloat) {
        let l = leftSlotCenterX + circle / 2
        let r = rightSlotMaxX - circle
        let third = (r - l) / 3
        return (l + third, l + 2 * third)
    }

    func rowTop(_ row: Int) -> CGFloat { topBar + CGFloat(row) * (rowHeight + rowGap) }
    /// Top of the keyboard (keys) view: row 1 extends its hit area 5 pt up (spec §4.1).
    var keysOriginY: CGFloat { rowTop(0) - 5 }
}

enum KBLayer: Equatable { case letters, numbers, symbols }

enum KBShiftState: Equatable { case off, once, locked }

enum KBKeyKind: Hashable {
    case char(String)
    case shift
    case delete
    case layer(KBLayer)
    case space
    case ret
    case globe

    var isChar: Bool {
        if case .char = self { return true }
        return false
    }
}

struct KBKey {
    let kind: KBKeyKind
    /// In keyboard-view coordinates.
    let frame: CGRect
    let row: Int
}

enum KBKeyLayout {
    static let letterRows: [[String]] = ["qwertyuiop", "asdfghjkl", "zxcvbnm"].map { $0.map { String($0) } }
    static let numberRows: [[String]] = [
        ["1", "2", "3", "4", "5", "6", "7", "8", "9", "0"],
        ["-", "/", ":", ";", "(", ")", "$", "&", "@", "\""],
        [".", ",", "?", "!", "'"],
    ]
    static let symbolRows: [[String]] = [
        ["[", "]", "{", "}", "#", "%", "^", "*", "+", "="],
        ["_", "\\", "|", "~", "<", ">", "€", "£", "¥", "•"],
        [".", ",", "?", "!", "'"],
    ]

    /// All keys for a layer, in keyboard-view coordinates (origin at `m.keysOriginY`).
    static func keys(layer: KBLayer, metrics m: KBMetrics, showGlobe: Bool) -> [KBKey] {
        let s = m.scale
        let gutter = 6.33 * s
        let gap = 5.33 * s
        let cw = m.contentWidth
        let x0 = m.insetLeft
        let keyW = (cw - 2 * gutter - 9 * gap) / 10
        let pitch = keyW + gap
        let h = m.rowHeight
        func y(_ row: Int) -> CGFloat { m.rowTop(row) - m.keysOriginY }

        let rows: [[String]]
        switch layer {
        case .letters: rows = letterRows
        case .numbers: rows = numberRows
        case .symbols: rows = symbolRows
        }
        var keys: [KBKey] = []

        // Rows 1 and 2: character rows, centred (row 2 of the letter layer has 9 keys).
        for row in 0..<2 {
            let chars = rows[row]
            let total = CGFloat(chars.count) * keyW + CGFloat(chars.count - 1) * gap
            let start = x0 + (cw - total) / 2
            for (i, c) in chars.enumerated() {
                keys.append(
                    KBKey(kind: .char(c), frame: CGRect(x: start + pitch * CGFloat(i), y: y(row), width: keyW, height: h), row: row))
            }
        }

        // Row 3: wide left key, characters, delete.
        let wide = 46.33 * s
        let leftKind: KBKeyKind
        switch layer {
        case .letters: leftKind = .shift
        case .numbers: leftKind = .layer(.symbols)
        case .symbols: leftKind = .layer(.numbers)
        }
        keys.append(KBKey(kind: leftKind, frame: CGRect(x: x0 + gutter, y: y(2), width: wide, height: h), row: 2))
        let chars3 = rows[2]
        if layer == .letters {
            let total = CGFloat(chars3.count) * keyW + CGFloat(chars3.count - 1) * gap
            let start = x0 + (cw - total) / 2
            for (i, c) in chars3.enumerated() {
                keys.append(
                    KBKey(kind: .char(c), frame: CGRect(x: start + pitch * CGFloat(i), y: y(2), width: keyW, height: h), row: 2))
            }
        } else {
            let w = 52 * s
            let total = CGFloat(chars3.count) * w + CGFloat(chars3.count - 1) * gap
            let start = x0 + (cw - total) / 2
            for (i, c) in chars3.enumerated() {
                keys.append(
                    KBKey(kind: .char(c), frame: CGRect(x: start + (w + gap) * CGFloat(i), y: y(2), width: w, height: h), row: 2))
            }
        }
        keys.append(KBKey(kind: .delete, frame: CGRect(x: x0 + cw - gutter - wide, y: y(2), width: wide, height: h), row: 2))

        // Row 4: layer key, [globe], space, return.
        let fw = 93.33 * s
        let gap4 = 5.67 * s
        let layerKind: KBKeyKind = layer == .letters ? .layer(.numbers) : .layer(.letters)
        var x = x0 + gutter
        if showGlobe {
            let small = 44 * s
            keys.append(KBKey(kind: layerKind, frame: CGRect(x: x, y: y(3), width: small, height: h), row: 3))
            x += small + gap4
            keys.append(KBKey(kind: .globe, frame: CGRect(x: x, y: y(3), width: small, height: h), row: 3))
            x += small + gap4
        } else {
            keys.append(KBKey(kind: layerKind, frame: CGRect(x: x, y: y(3), width: fw, height: h), row: 3))
            x += fw + gap4
        }
        let retX = x0 + cw - gutter - fw
        keys.append(KBKey(kind: .space, frame: CGRect(x: x, y: y(3), width: max(40, retX - gap4 - x), height: h), row: 3))
        keys.append(KBKey(kind: .ret, frame: CGRect(x: retX, y: y(3), width: fw, height: h), row: 3))
        return keys
    }
}
