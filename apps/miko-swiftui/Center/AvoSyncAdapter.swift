// SPDX-License-Identifier: GPL-3.0-only
import Foundation

extension CenterModel {
    func routeAvoSync(_ method: String, _ params: [String: Any], done: @escaping CenterRequestTracker.Completion) {
        if ["sync.display", "sync.set_display", "sync.report"].contains(method) {
            done(.success(NSNull()))
            return
        }
        sendCenterRequest(method, params, onProgress: nil, readTimeout: nil, done: done)
    }
}
