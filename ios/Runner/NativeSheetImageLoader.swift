import ImageIO
import UIKit

func nativeSheetImageSessionConfiguration() -> URLSessionConfiguration {
    let configuration = URLSessionConfiguration.ephemeral
    configuration.timeoutIntervalForRequest = 10
    configuration.timeoutIntervalForResource = 15
    configuration.httpMaximumConnectionsPerHost = 4
    configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
    configuration.urlCache = nil
    configuration.httpCookieStorage = nil
    configuration.httpShouldSetCookies = false
    configuration.urlCredentialStorage = nil
    return configuration
}

final class NativeSheetImageLoadToken {
    private let lock = NSLock()
    private var cancellationHandler: (() -> Void)?
    private var cancelled = false

    var isCancelled: Bool {
        lock.lock()
        let value = cancelled
        lock.unlock()
        return value
    }

    func installCancellationHandler(_ handler: @escaping () -> Void) {
        lock.lock()
        if cancelled {
            lock.unlock()
            handler()
            return
        }
        cancellationHandler = handler
        lock.unlock()
    }

    func cancel() {
        lock.lock()
        guard !cancelled else {
            lock.unlock()
            return
        }
        cancelled = true
        let handler = cancellationHandler
        cancellationHandler = nil
        lock.unlock()
        handler?()
    }
}

private struct NativeSheetHTTPOrigin: Equatable {
    let scheme: String
    let host: String
    let port: Int

    init?(_ url: URL) {
        guard let components = URLComponents(
            url: url,
            resolvingAgainstBaseURL: false
        ),
        let rawScheme = components.scheme?.lowercased(),
        rawScheme == "http" || rawScheme == "https",
        let rawHost = components.host?.lowercased(),
        !rawHost.isEmpty,
        components.user == nil,
        components.password == nil else {
            return nil
        }
        scheme = rawScheme
        host = rawHost
        port = components.port ?? (rawScheme == "https" ? 443 : 80)
    }
}

func nativeSheetRedirectStaysWithinOrigin(
    originalURL: URL,
    redirectURL: URL
) -> Bool {
    guard let original = NativeSheetHTTPOrigin(originalURL),
          let redirected = NativeSheetHTTPOrigin(redirectURL) else {
        return false
    }
    if original == redirected {
        return true
    }

    // Google's public favicon endpoint always redirects the headerless image
    // request to a numbered gstatic shard. Keep the general same-origin rule,
    // but allow this exact HTTPS asset hop so source favicons can render.
    guard original.scheme == "https",
          original.host == "www.google.com",
          original.port == 443,
          originalURL.path == "/s2/favicons",
          redirected.scheme == "https",
          redirected.port == 443,
          redirectURL.path == "/faviconV2" else {
        return false
    }
    return redirected.host.range(
        of: #"^t[0-9]+\.gstatic\.com$"#,
        options: .regularExpression
    ) != nil
}

/// Builds an image request without allowing caller-supplied credentials to
/// choose their own destination. Headerless HTTP(S) URLs remain valid, while
/// nonempty headers are forwarded only for the explicitly trusted origin.
func nativeSheetImageRequest(
    rawUrl: String,
    headers: [String: String],
    trustedServerOriginURL: URL?
) -> URLRequest? {
    guard let url = URL(string: rawUrl),
          let targetOrigin = NativeSheetHTTPOrigin(url) else {
        return nil
    }
    var request = URLRequest(url: url)
    guard !headers.isEmpty,
          let trustedServerOriginURL,
          let trustedOrigin = NativeSheetHTTPOrigin(trustedServerOriginURL),
          targetOrigin == trustedOrigin else {
        return request
    }
    for (key, value) in headers {
        request.setValue(value, forHTTPHeaderField: key)
    }
    return request
}

final class NativeSheetRequestAdmission {
    private let lock = NSLock()
    private let limit: Int
    private var outstanding = 0

    init(limit: Int) {
        self.limit = max(1, limit)
    }

    func acquire() -> Bool {
        lock.lock()
        guard outstanding < limit else {
            lock.unlock()
            return false
        }
        outstanding += 1
        lock.unlock()
        return true
    }

    func release() {
        lock.lock()
        outstanding = max(0, outstanding - 1)
        lock.unlock()
    }

    var count: Int {
        lock.lock()
        let value = outstanding
        lock.unlock()
        return value
    }
}

private final class NativeSheetBoundedImageClient: NSObject, URLSessionDataDelegate {
    static let shared = NativeSheetBoundedImageClient()
    private static let maximumOutstandingRequests = 24

    private final class RequestState {
        let maxBytes: Int
        let originalURL: URL
        let completion: (Data?) -> Void
        var receivedData = Data()

        init(
            maxBytes: Int,
            originalURL: URL,
            completion: @escaping (Data?) -> Void
        ) {
            self.maxBytes = maxBytes
            self.originalURL = originalURL
            self.completion = completion
        }
    }

    private let delegateQueue: OperationQueue = {
        let queue = OperationQueue()
        queue.name = "app.cogwheel.conduit.native-sheet-image-network"
        queue.qualityOfService = .userInitiated
        queue.maxConcurrentOperationCount = 1
        return queue
    }()
    private let stateLock = NSLock()
    private let admission = NativeSheetRequestAdmission(
        limit: NativeSheetBoundedImageClient.maximumOutstandingRequests
    )
    private var requests: [Int: RequestState] = [:]
    private lazy var session = URLSession(
        configuration: nativeSheetImageSessionConfiguration(),
        delegate: self,
        delegateQueue: delegateQueue
    )

    private override init() {
        super.init()
    }

    func load(
        _ request: URLRequest,
        maxBytes: Int,
        completion: @escaping (Data?) -> Void
    ) -> NativeSheetImageLoadToken {
        let token = NativeSheetImageLoadToken()
        guard maxBytes > 0,
              let originalURL = request.url,
              NativeSheetHTTPOrigin(originalURL) != nil,
              admission.acquire() else {
            completion(nil)
            token.cancel()
            return token
        }

        let task = session.dataTask(with: request)
        let state = RequestState(
            maxBytes: maxBytes,
            originalURL: originalURL,
            completion: completion
        )
        stateLock.lock()
        requests[task.taskIdentifier] = state
        stateLock.unlock()
        token.installCancellationHandler { [weak self, weak task] in
            task?.cancel()
            self?.finish(taskIdentifier: task?.taskIdentifier, data: nil)
        }
        task.resume()
        return token
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        guard let state = requestState(for: task.taskIdentifier),
              let redirectURL = request.url,
              nativeSheetRedirectStaysWithinOrigin(
                originalURL: state.originalURL,
                redirectURL: redirectURL
              ) else {
            completionHandler(nil)
            task.cancel()
            finish(taskIdentifier: task.taskIdentifier, data: nil)
            return
        }
        completionHandler(request)
    }

    func urlSession(
        _ session: URLSession,
        dataTask: URLSessionDataTask,
        didReceive response: URLResponse,
        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
    ) {
        guard let state = requestState(for: dataTask.taskIdentifier) else {
            completionHandler(.cancel)
            return
        }
        if let http = response as? HTTPURLResponse,
           !(200..<300).contains(http.statusCode) {
            completionHandler(.cancel)
            finish(taskIdentifier: dataTask.taskIdentifier, data: nil)
            return
        }
        if let mimeType = response.mimeType,
           !mimeType.lowercased().hasPrefix("image/") {
            completionHandler(.cancel)
            finish(taskIdentifier: dataTask.taskIdentifier, data: nil)
            return
        }
        if response.expectedContentLength > Int64(state.maxBytes) {
            completionHandler(.cancel)
            finish(taskIdentifier: dataTask.taskIdentifier, data: nil)
            return
        }
        if response.expectedContentLength > 0 {
            stateLock.lock()
            state.receivedData.reserveCapacity(
                min(Int(response.expectedContentLength), state.maxBytes)
            )
            stateLock.unlock()
        }
        completionHandler(.allow)
    }

    func urlSession(
        _ session: URLSession,
        dataTask: URLSessionDataTask,
        didReceive data: Data
    ) {
        stateLock.lock()
        guard let state = requests[dataTask.taskIdentifier] else {
            stateLock.unlock()
            dataTask.cancel()
            return
        }
        guard data.count <= state.maxBytes - state.receivedData.count else {
            stateLock.unlock()
            dataTask.cancel()
            finish(taskIdentifier: dataTask.taskIdentifier, data: nil)
            return
        }
        state.receivedData.append(data)
        stateLock.unlock()
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        didCompleteWithError error: Error?
    ) {
        stateLock.lock()
        let state = requests[task.taskIdentifier]
        let data = error == nil && state?.receivedData.isEmpty == false
            ? state?.receivedData
            : nil
        stateLock.unlock()
        guard state != nil else { return }
        finish(taskIdentifier: task.taskIdentifier, data: data)
    }

    private func requestState(for taskIdentifier: Int) -> RequestState? {
        stateLock.lock()
        let state = requests[taskIdentifier]
        stateLock.unlock()
        return state
    }

    private func finish(taskIdentifier: Int?, data: Data?) {
        guard let taskIdentifier else { return }
        stateLock.lock()
        let state = requests.removeValue(forKey: taskIdentifier)
        stateLock.unlock()
        guard let state else { return }
        admission.release()
        state.completion(data)
    }
}

enum NativeSheetImageLoader {
    private final class InFlightRequest {
        let requestId: UUID
        var callbacks: [UUID: (NativeSheetImageLoadToken, (UIImage) -> Void)]
        var networkToken: NativeSheetImageLoadToken?

        init(
            requestId: UUID,
            callbackId: UUID,
            token: NativeSheetImageLoadToken,
            completion: @escaping (UIImage) -> Void
        ) {
            self.requestId = requestId
            callbacks = [callbackId: (token, completion)]
        }
    }

    private static let maxEncodedBytes = 2 * 1024 * 1024
    private static let cache: NSCache<NSString, UIImage> = {
        let cache = NSCache<NSString, UIImage>()
        cache.countLimit = 128
        cache.totalCostLimit = 8 * 1024 * 1024
        return cache
    }()
    private static let decodedImages = NativeSheetDecodedImages()
    private static let stateLock = NSLock()
    private static var inFlight: [NSString: InFlightRequest] = [:]
    private static var avatarHashExecutionObserver: ((Bool) -> Void)?
    private static let processingQueue = DispatchQueue(
        label: "app.cogwheel.conduit.native-sheet-images",
        qos: .userInitiated
    )

    static func setAvatarHashExecutionObserverForTesting(
        _ observer: ((Bool) -> Void)?
    ) {
        stateLock.lock()
        avatarHashExecutionObserver = observer
        stateLock.unlock()
    }

    @discardableResult
    static func load(
        rawUrl: String,
        headers: [String: String] = [:],
        trustedServerOriginURL: URL? = nil,
        targetPixelSize: Int = 96,
        completion: @escaping (UIImage) -> Void
    ) -> NativeSheetImageLoadToken {
        let token = NativeSheetImageLoadToken()
        if rawUrl.hasPrefix("data:image") {
            processingQueue.async {
                guard !token.isCancelled else { return }
                guard let image = decodeDataImage(
                    rawUrl,
                    targetPixelSize: targetPixelSize
                ) else { return }
                deliver(image, token: token, completion: completion)
            }
            return token
        }

        guard let request = nativeSheetImageRequest(
            rawUrl: rawUrl,
            headers: headers,
            trustedServerOriginURL: trustedServerOriginURL
        ) else {
            return token
        }

        let forwardedHeaders = request.allHTTPHeaderFields ?? [:]
        let baseKey = nativeSheetImageCacheKey(
            rawUrl: rawUrl,
            headers: forwardedHeaders
        )
        let cacheKey = NSString(string: "\(baseKey)#px=\(targetPixelSize)")
        if let cached = cache.object(forKey: cacheKey) {
            deliver(cached, token: token, completion: completion)
            return token
        }

        let callbackId = UUID()
        let requestId = register(
            cacheKey: cacheKey,
            callbackId: callbackId,
            token: token,
            completion: completion
        )
        guard let requestId else { return token }

        let networkToken = NativeSheetBoundedImageClient.shared.load(
            request,
            maxBytes: maxEncodedBytes
        ) { data in
            processingQueue.async {
                let image = data.flatMap {
                    downsample(data: $0, targetPixelSize: targetPixelSize)
                }
                finish(
                    cacheKey: cacheKey,
                    requestId: requestId,
                    image: image
                )
            }
        }
        installNetworkToken(
            networkToken,
            cacheKey: cacheKey,
            requestId: requestId
        )
        return token
    }

    @discardableResult
    static func load(
        data: Data,
        cacheIdentifier: String? = nil,
        targetPixelSize: Int,
        completion onImage: @escaping (UIImage) -> Void
    ) -> NativeSheetImageLoadToken {
        let token = NativeSheetImageLoadToken()
        guard !data.isEmpty, data.count <= maxEncodedBytes else { return token }
        let row = cacheIdentifier.map { "\($0)#px=\(targetPixelSize)" }
        if let row, let shown = decodedImages.image(for: data, row: row) {
            deliver(shown, token: token, completion: onImage)
            return token
        }
        let completion: (UIImage) -> Void = { image in
            if let row { decodedImages.keep(image, for: data, row: row) }
            onImage(image)
        }
        processingQueue.async {
            guard !token.isCancelled else { return }
            stateLock.lock()
            let observer = avatarHashExecutionObserver
            stateLock.unlock()
            observer?(Thread.isMainThread)
            let cacheKey = cacheIdentifier.map {
                nativeSheetAvatarDataCacheKey(
                    cacheIdentifier: $0,
                    data: data,
                    targetPixelSize: targetPixelSize
                )
            }
            guard !token.isCancelled else { return }
            if let cacheKey, let cached = cache.object(forKey: cacheKey) {
                deliver(cached, token: token, completion: completion)
                return
            }
            if let cacheKey {
                let callbackId = UUID()
                let requestId = register(
                    cacheKey: cacheKey,
                    callbackId: callbackId,
                    token: token,
                    completion: completion
                )
                guard let requestId else { return }
                let image = downsample(
                    data: data,
                    targetPixelSize: targetPixelSize
                )
                finish(
                    cacheKey: cacheKey,
                    requestId: requestId,
                    image: image
                )
                return
            }
            let image = downsample(
                data: data,
                targetPixelSize: targetPixelSize
            )
            if let image {
                deliver(image, token: token, completion: completion)
            }
        }
        return token
    }

    private static func register(
        cacheKey: NSString,
        callbackId: UUID,
        token: NativeSheetImageLoadToken,
        completion: @escaping (UIImage) -> Void
    ) -> UUID? {
        stateLock.lock()
        let requestId: UUID?
        if let request = inFlight[cacheKey] {
            request.callbacks[callbackId] = (token, completion)
            requestId = nil
        } else {
            let newRequestId = UUID()
            inFlight[cacheKey] = InFlightRequest(
                requestId: newRequestId,
                callbackId: callbackId,
                token: token,
                completion: completion
            )
            requestId = newRequestId
        }
        stateLock.unlock()
        token.installCancellationHandler {
            cancelSubscriber(cacheKey: cacheKey, callbackId: callbackId)
        }
        return requestId
    }

    private static func cancelSubscriber(
        cacheKey: NSString,
        callbackId: UUID
    ) {
        var networkToken: NativeSheetImageLoadToken?
        stateLock.lock()
        if let request = inFlight[cacheKey] {
            request.callbacks.removeValue(forKey: callbackId)
            if request.callbacks.isEmpty {
                inFlight.removeValue(forKey: cacheKey)
                networkToken = request.networkToken
            }
        }
        stateLock.unlock()
        networkToken?.cancel()
    }

    private static func installNetworkToken(
        _ token: NativeSheetImageLoadToken,
        cacheKey: NSString,
        requestId: UUID
    ) {
        stateLock.lock()
        if let request = inFlight[cacheKey],
           request.requestId == requestId,
           !request.callbacks.isEmpty {
            request.networkToken = token
            stateLock.unlock()
        } else {
            stateLock.unlock()
            token.cancel()
        }
    }

    private static func finish(
        cacheKey: NSString,
        requestId: UUID,
        image: UIImage?
    ) {
        stateLock.lock()
        let request: InFlightRequest?
        if inFlight[cacheKey]?.requestId == requestId {
            request = inFlight.removeValue(forKey: cacheKey)
        } else {
            request = nil
        }
        stateLock.unlock()
        guard let request else { return }
        if let image {
            let pixelWidth = Int(image.size.width * image.scale)
            let pixelHeight = Int(image.size.height * image.scale)
            cache.setObject(
                image,
                forKey: cacheKey,
                cost: max(1, pixelWidth * pixelHeight * 4)
            )
        }
        guard let image else { return }
        DispatchQueue.main.async {
            request.callbacks.values.forEach { token, callback in
                guard !token.isCancelled else { return }
                callback(image)
            }
        }
    }

    /// Narrow test seam for reproducing stale completion and token-install
    /// races without issuing a real network request.
    static func beginInFlightRequestForTesting(
        cacheKey: NSString,
        completion: @escaping (UIImage) -> Void
    ) -> (token: NativeSheetImageLoadToken, requestId: UUID?) {
        let token = NativeSheetImageLoadToken()
        let requestId = register(
            cacheKey: cacheKey,
            callbackId: UUID(),
            token: token,
            completion: completion
        )
        return (token, requestId)
    }

    static func installNetworkTokenForTesting(
        _ token: NativeSheetImageLoadToken,
        cacheKey: NSString,
        requestId: UUID
    ) {
        installNetworkToken(
            token,
            cacheKey: cacheKey,
            requestId: requestId
        )
    }

    static func finishInFlightRequestForTesting(
        cacheKey: NSString,
        requestId: UUID,
        image: UIImage?
    ) {
        finish(cacheKey: cacheKey, requestId: requestId, image: image)
    }

    private static func deliver(
        _ image: UIImage,
        token: NativeSheetImageLoadToken,
        completion: @escaping (UIImage) -> Void
    ) {
        let callback = {
            guard !token.isCancelled else { return }
            completion(image)
        }
        if Thread.isMainThread {
            callback()
        } else {
            DispatchQueue.main.async(execute: callback)
        }
    }

    private static func decodeDataImage(
        _ dataUrl: String,
        targetPixelSize: Int
    ) -> UIImage? {
        guard let commaIndex = dataUrl.firstIndex(of: ",") else {
            return nil
        }
        let payload = dataUrl[dataUrl.index(after: commaIndex)...]
        // A base64 payload is roughly 4/3 the decoded size. Reject it before
        // allocating a potentially huge intermediary String/Data pair.
        guard payload.utf8.count <= (maxEncodedBytes * 4 / 3) + 8 else {
            return nil
        }
        guard let data = Data(base64Encoded: String(payload)),
              data.count <= maxEncodedBytes else {
            return nil
        }
        return downsample(data: data, targetPixelSize: targetPixelSize)
    }

    private static func downsample(
        data: Data,
        targetPixelSize: Int
    ) -> UIImage? {
        autoreleasepool {
            guard targetPixelSize > 0,
                  let source = CGImageSourceCreateWithData(
                      data as CFData,
                      [kCGImageSourceShouldCache: false] as CFDictionary
                  ) else { return nil }
            let options: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceShouldCacheImmediately: true,
                kCGImageSourceThumbnailMaxPixelSize: targetPixelSize,
            ]
            guard let cgImage = CGImageSourceCreateThumbnailAtIndex(
                source,
                0,
                options as CFDictionary
            ) else { return nil }
            return UIImage(cgImage: cgImage)
        }
    }
}
