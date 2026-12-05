import Foundation
import CoreGraphics
import ImageIO
import Vision

struct OcrItem: Codable {
    let text: String
    let x: Int
    let y: Int
    let w: Int
    let h: Int
    let conf: Double
}

struct ColorShare: Codable {
    let hex: String
    let pct: Double
}

struct ImageReport: Codable {
    let path: String
    let ok: Bool
    let error: String?
    let width: Int
    let height: Int
    let file_bytes: Int64
    let theme: String
    let avg_luma: Double
    let luma_std: Double
    let edge_ratio: Double
    let blank_screen: Bool
    let blank_reason: String?
    let dominant_colors: [ColorShare]
    let quadrant_luma: [String: Double]
    let ocr_count: Int
    let ocr_truncated: Bool
    let ocr_lines: [OcrItem]
    let elapsed_ms: Int
}

func makeErrorReport(path: String, message: String, t0: CFAbsoluteTime) -> ImageReport {
    return ImageReport(
        path: path,
        ok: false,
        error: message,
        width: 0,
        height: 0,
        file_bytes: 0,
        theme: "unknown",
        avg_luma: 0,
        luma_std: 0,
        edge_ratio: 0,
        blank_screen: false,
        blank_reason: nil,
        dominant_colors: [],
        quadrant_luma: [:],
        ocr_count: 0,
        ocr_truncated: false,
        ocr_lines: [],
        elapsed_ms: Int((CFAbsoluteTimeGetCurrent() - t0) * 1000)
    )
}

func analyzePixels(_ cgImage: CGImage) -> (
    avgLuma: Double,
    lumaStd: Double,
    edgeRatio: Double,
    theme: String,
    blank: Bool,
    blankReason: String?,
    dominant: [ColorShare],
    quadrants: [String: Double]
) {
    let sampleW = min(160, max(16, cgImage.width))
    let sampleH = min(160, max(16, cgImage.height))
    let bytesPerPixel = 4
    let bytesPerRow = sampleW * bytesPerPixel
    var buffer = [UInt8](repeating: 0, count: sampleH * bytesPerRow)

    let colorSpace = CGColorSpaceCreateDeviceRGB()
    let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
    guard let ctx = CGContext(
        data: &buffer,
        width: sampleW,
        height: sampleH,
        bitsPerComponent: 8,
        bytesPerRow: bytesPerRow,
        space: colorSpace,
        bitmapInfo: bitmapInfo
    ) else {
        return (0, 0, 0, "unknown", false, nil, [], [:])
    }
    ctx.interpolationQuality = .low
    ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: sampleW, height: sampleH))

    let total = sampleW * sampleH
    var lumas = [Double](repeating: 0, count: total)
    var sumLuma = 0.0
    var darkPx = 0
    var lightPx = 0
    var colorBuckets: [Int: Int] = [:]

    var qSum = [0.0, 0.0, 0.0, 0.0] // TL, TR, BL, BR
    var qCnt = [0, 0, 0, 0]
    let midX = sampleW / 2
    let midY = sampleH / 2

    for y in 0..<sampleH {
        let rowOff = y * bytesPerRow
        for x in 0..<sampleW {
            let off = rowOff + x * bytesPerPixel
            let r = Double(buffer[off])
            let g = Double(buffer[off + 1])
            let b = Double(buffer[off + 2])
            let luma = 0.2126 * r + 0.7152 * g + 0.0722 * b
            let idx = y * sampleW + x
            lumas[idx] = luma
            sumLuma += luma
            if luma < 75 { darkPx += 1 }
            else if luma > 180 { lightPx += 1 }

            let qr = Int(buffer[off]) & 0xF0
            let qg = Int(buffer[off + 1]) & 0xF0
            let qb = Int(buffer[off + 2]) & 0xF0
            let key = (qr << 16) | (qg << 8) | qb
            colorBuckets[key, default: 0] += 1

            let qi = (y < midY ? 0 : 2) + (x < midX ? 0 : 1)
            qSum[qi] += luma
            qCnt[qi] += 1
        }
    }

    let avg = sumLuma / Double(total)
    var varSum = 0.0
    for l in lumas {
        let d = l - avg
        varSum += d * d
    }
    let std = sqrt(varSum / Double(total))

    var edges = 0
    var comparisons = 0
    for y in 0..<sampleH {
        for x in 0..<sampleW {
            let l = lumas[y * sampleW + x]
            if x + 1 < sampleW {
                comparisons += 1
                if abs(l - lumas[y * sampleW + x + 1]) > 18.0 { edges += 1 }
            }
            if y + 1 < sampleH {
                comparisons += 1
                if abs(l - lumas[(y + 1) * sampleW + x]) > 18.0 { edges += 1 }
            }
        }
    }
    let edgeRatio = comparisons > 0 ? Double(edges) / Double(comparisons) : 0.0

    let darkRatio = Double(darkPx) / Double(total)
    let lightRatio = Double(lightPx) / Double(total)
    let theme: String
    if darkRatio >= 0.55 { theme = "dark" }
    else if lightRatio >= 0.55 { theme = "light" }
    else { theme = "mixed" }

    var blank = false
    var blankReason: String? = nil
    if std < 3.0 && edgeRatio < 0.005 {
        blank = true
        if avg < 18 { blankReason = "solid_black" }
        else if avg > 238 { blankReason = "solid_white" }
        else { blankReason = "near_uniform_canvas" }
    }

    let topColors = colorBuckets.sorted { $0.value > $1.value }.prefix(4).map { (k, v) -> ColorShare in
        let r = (k >> 16) & 0xFF
        let g = (k >> 8) & 0xFF
        let b = k & 0xFF
        let hex = String(format: "#%02x%02x%02x", r, g, b)
        let pct = (Double(v) * 1000.0 / Double(total)).rounded() / 10.0
        return ColorShare(hex: hex, pct: pct)
    }

    let round1 = { (v: Double) -> Double in (v * 10.0).rounded() / 10.0 }
    let quadrants: [String: Double] = [
        "top_left": qCnt[0] > 0 ? round1(qSum[0] / Double(qCnt[0])) : 0,
        "top_right": qCnt[1] > 0 ? round1(qSum[1] / Double(qCnt[1])) : 0,
        "bottom_left": qCnt[2] > 0 ? round1(qSum[2] / Double(qCnt[2])) : 0,
        "bottom_right": qCnt[3] > 0 ? round1(qSum[3] / Double(qCnt[3])) : 0,
    ]

    return (
        round1(avg),
        round1(std),
        (edgeRatio * 1000.0).rounded() / 1000.0,
        theme,
        blank,
        blankReason,
        topColors,
        quadrants
    )
}

func runOcr(_ cgImage: CGImage, fast: Bool) -> [OcrItem] {
    let request = VNRecognizeTextRequest()
    request.recognitionLevel = fast ? .fast : .accurate
    request.usesLanguageCorrection = !fast
    request.recognitionLanguages = ["zh-Hans", "zh-Hant", "en-US"]
    request.automaticallyDetectsLanguage = true

    let handler = VNImageRequestHandler(cgImage: cgImage, options: [:])
    do {
        try handler.perform([request])
    } catch {
        return []
    }

    guard let obs = request.results else { return [] }
    var raw: [(text: String, x: Double, y: Double, w: Double, h: Double, conf: Double)] = []
    for o in obs {
        guard let top = o.topCandidates(1).first else { continue }
        let trimmed = top.string.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { continue }
        let bb = o.boundingBox
        // Convert Vision bottom-left origin to intuitive top-left percentage coordinates
        let topY = max(0.0, min(1.0, 1.0 - bb.maxY))
        raw.append((trimmed, bb.minX, topY, bb.width, bb.height, Double(top.confidence)))
    }

    // Sort in natural reading order: top-to-bottom (row tolerance ~1.6%), left-to-right
    raw.sort { a, b in
        if abs(a.y - b.y) > 0.016 {
            return a.y < b.y
        }
        return a.x < b.x
    }

    return raw.map { item in
        OcrItem(
            text: item.text,
            x: Int((item.x * 100.0).rounded()),
            y: Int((item.y * 100.0).rounded()),
            w: Int((item.w * 100.0).rounded()),
            h: Int((item.h * 100.0).rounded()),
            conf: (item.conf * 100.0).rounded() / 100.0
        )
    }
}

func analyzeImage(path: String, noOcr: Bool, fast: Bool, maxLines: Int) -> ImageReport {
    let t0 = CFAbsoluteTimeGetCurrent()
    let url = URL(fileURLWithPath: path)
    let fm = FileManager.default
    guard fm.fileExists(atPath: path) else {
        return makeErrorReport(path: path, message: "file not found", t0: t0)
    }
    let attrs = try? fm.attributesOfItem(atPath: path)
    let fileBytes = (attrs?[.size] as? NSNumber)?.int64Value ?? 0

    guard let src = CGImageSourceCreateWithURL(url as CFURL, nil),
          let cgImage = CGImageSourceCreateImageAtIndex(src, 0, nil) else {
        return makeErrorReport(path: path, message: "unsupported or corrupt image file", t0: t0)
    }

    let px = analyzePixels(cgImage)
    var lines: [OcrItem] = []
    var totalCount = 0
    var truncated = false
    if !noOcr {
        let all = runOcr(cgImage, fast: fast)
        totalCount = all.count
        if all.count > maxLines {
            lines = Array(all.prefix(maxLines))
            truncated = true
        } else {
            lines = all
        }
    }

    return ImageReport(
        path: path,
        ok: true,
        error: nil,
        width: cgImage.width,
        height: cgImage.height,
        file_bytes: fileBytes,
        theme: px.theme,
        avg_luma: px.avgLuma,
        luma_std: px.lumaStd,
        edge_ratio: px.edgeRatio,
        blank_screen: px.blank,
        blank_reason: px.blankReason,
        dominant_colors: px.dominant,
        quadrant_luma: px.quadrants,
        ocr_count: totalCount,
        ocr_truncated: truncated,
        ocr_lines: lines,
        elapsed_ms: Int((CFAbsoluteTimeGetCurrent() - t0) * 1000)
    )
}

var noOcr = false
var fast = false
var maxLines = 120
var paths: [String] = []

var i = 1
let args = CommandLine.arguments
while i < args.count {
    let a = args[i]
    if a == "--no-ocr" {
        noOcr = true
    } else if a == "--fast" {
        fast = true
    } else if a == "--max-lines", i + 1 < args.count {
        i += 1
        maxLines = max(1, Int(args[i]) ?? 120)
    } else if !a.hasPrefix("-") {
        paths.append(a)
    }
    i += 1
}

if paths.isEmpty {
    fputs("Usage: gbatch-vision [--no-ocr] [--fast] [--max-lines N] <image_path...>\n", stderr)
    exit(2)
}

let reports = paths.map { analyzeImage(path: $0, noOcr: noOcr, fast: fast, maxLines: maxLines) }
let encoder = JSONEncoder()
encoder.outputFormatting = [.sortedKeys]
if let data = try? encoder.encode(reports), let str = String(data: data, encoding: .utf8) {
    print(str)
    let anyFail = reports.contains { !$0.ok }
    exit(anyFail ? 1 : 0)
} else {
    fputs("Failed to encode JSON report\n", stderr)
    exit(1)
}
