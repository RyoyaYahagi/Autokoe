import Foundation

enum AutoLearnReviewEligibility {
    static func accepts(source: String?, destination: String) -> Bool {
        AutoLearnLocalReviewPolicy.accepts(source: source, destination: destination)
    }
}
