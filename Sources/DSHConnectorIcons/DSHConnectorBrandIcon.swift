#if os(iOS)
import SwiftUI
import UIKit

public enum DSHConnectorBrand: String, CaseIterable, Sendable {
    case github
    case googleDrive = "googledrive"
    case linear
    case notion

    public var name: String {
        switch self {
        case .github: return "GitHub"
        case .googleDrive: return "Google Drive"
        case .linear: return "Linear"
        case .notion: return "Notion"
        }
    }

    /// The host explicitly selects the provider associated with its connector.
    @MainActor public var image: UIImage? {
        UIImage(named: "connector-\(rawValue)", in: Bundle.module, compatibleWith: nil)
    }
}

@MainActor
public struct DSHConnectorBrandIcon: View {
    private let brand: DSHConnectorBrand

    public init(_ brand: DSHConnectorBrand) {
        self.brand = brand
    }

    public var body: some View {
        let icon = brand.image.map(Image.init(uiImage:)) ?? Image(systemName: "link")
        icon.renderingMode(.template)
            .resizable()
            .scaledToFit()
            .accessibilityLabel(Text(brand.name))
    }
}
#endif
