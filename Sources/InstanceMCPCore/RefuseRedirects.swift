import Foundation

/// A `URLSessionTaskDelegate` that refuses every HTTP redirect: the 3xx is
/// delivered as the final response and no second request is made, so a
/// credential on the original request can never be re-sent to a redirect target.
final class RefuseRedirects: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)   // deliver the 3xx as the response; no second request
    }
}