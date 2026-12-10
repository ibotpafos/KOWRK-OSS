import Foundation

@main
enum DesktopImagePreviewTests {
    static func attachment(_ name: String, kind: String = "file", size: Int64 = 1) -> Message.Attachment {
        let json = #"{"id":"a","name":"\#(name)","size":\#(size),"kind":"\#(kind)"}"#
        return try! JSONDecoder().decode(Message.Attachment.self, from: Data(json.utf8))
    }

    static func main() {
        for name in ["photo.png", "PICTURE.JPG", "anim.gif", "shot.webp", "scan.heic", "old.bmp"] {
            precondition(attachment(name).isImage, name)
        }
        for name in ["notes.pdf", "archive.zip", "noext", "photo.png.exe", ".hidden"] {
            precondition(!attachment(name).isImage, name)
        }
        precondition(!attachment("note.m4a", kind: "voice").isImage)
        let limit: Int64 = 4 * 1024 * 1024
        precondition(attachment("small.png", size: limit).usesInlinePreview)
        let original = attachment("large.png", size: limit + 1)
        precondition(original.isImage && !original.usesInlinePreview)
        print("Desktop image preview passed")
    }
}
