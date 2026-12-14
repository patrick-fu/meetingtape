import Foundation

struct LibrarySelection {
    let id: String
    let reviewID: String
    let token = UUID()

    init(_ item: RecordingItem) {
        id = item.id
        reviewID = item.reviewID
    }

    func matches(_ item: RecordingItem) -> Bool {
        id == item.id && reviewID == item.reviewID
    }
}
