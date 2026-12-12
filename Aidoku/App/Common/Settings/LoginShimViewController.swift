//
//  LoginShimViewController.swift
//  Aidoku
//
//  Created by Skitty on 9/20/25.
//

import AuthenticationServices
import UIKit

class LoginShimViewController: UIViewController, ASWebAuthenticationPresentationContextProviding {
    func presentationAnchor(for session: ASWebAuthenticationSession) -> ASPresentationAnchor {
        // Anchor to the app's real window. A bare ASPresentationAnchor() is a detached window with
        // no scene, which on iPad (multiple scenes, Stage Manager, windowed apps) can leave the
        // login sheet unpresented or the callback undelivered.
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let active = scenes.first { $0.activationState == .foregroundActive } ?? scenes.first
        if let window = active?.windows.first(where: \.isKeyWindow) ?? active?.windows.first {
            return window
        }
        if let active {
            return ASPresentationAnchor(windowScene: active)
        }
        return ASPresentationAnchor()
    }
}
