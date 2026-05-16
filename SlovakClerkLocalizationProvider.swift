//
//  SlovakClerkLocalizationProvider.swift
//
//  Fallback Slovak localization provider.
//  Clerk 0.67.0 in this project does not expose `ClerkLocalizationProviding` or `ClerkLocalizationKey`,
//  so this provider uses simple string keys instead.
//

import Foundation
import Clerk

public struct SlovakClerkLocalizationProvider {
    public func string(for key: String) -> String? {
        switch key {
        case "enterPassword.title":
            return "Zadajte heslo"
        case "enterPassword.placeholder":
            return "Zadajte svoje heslo"
        case "continue":
            return "Pokračovať"
        case "useAnotherMethod":
            return "Použiť inú metódu"
        case "forgotPassword":
            return "Zabudli ste heslo?"
        case "signIn.title":
            return "Prihlásenie"
        case "signUp.title":
            return "Registrácia"
        case "emailAddress.label":
            return "E‑mailová adresa"
        case "password.label":
            return "Heslo"
        case "back":
            return "Späť"
        case "signOut":
            return "Odhlásiť sa"
        default:
            return nil
        }
    }
}
