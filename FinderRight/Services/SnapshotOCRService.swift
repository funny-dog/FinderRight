import CoreGraphics
import FinderRightKit
import Foundation
import Vision

/// 基于系统 Vision 框架的纯本地截图文字识别服务（零网络请求、零第三方依赖）。
enum SnapshotOCRService {
    private static let queue = DispatchQueue(label: "com.finderright.snapshot.ocr", qos: .userInitiated)
    // 不开启 automaticallyDetectsLanguage（首次全语言模型加载会耗时 20+ 秒）；
    // 直接指定中英双语，实测冷启动约 150 ms 且中英混排准确。
    private static let recognitionLanguages = ["zh-Hans", "en-US"]

    /// 识别图像中的文字并按视觉阅读顺序拼接为整洁的多行文本。
    static func recognizeText(in cgImage: CGImage, completion: @escaping (Result<String, Error>) -> Void) {
        queue.async {
            do {
                let request = VNRecognizeTextRequest()
                request.recognitionLevel = .accurate
                request.usesLanguageCorrection = true
                request.recognitionLanguages = recognitionLanguages
                let handler = VNImageRequestHandler(cgImage: cgImage, options: [:])
                try handler.perform([request])
                let observations = request.results ?? []
                let blocks = observations.compactMap { observation -> ScreenshotOCRTextBlock? in
                    guard let top = observation.topCandidates(1).first else { return nil }
                    return ScreenshotOCRTextBlock(text: top.string, boundingBox: observation.boundingBox)
                }
                let text = ScreenshotOCRTextLayout.joinLines(blocks)
                DispatchQueue.main.async {
                    completion(.success(text))
                }
            } catch {
                DispatchQueue.main.async {
                    completion(.failure(error))
                }
            }
        }
    }
}
