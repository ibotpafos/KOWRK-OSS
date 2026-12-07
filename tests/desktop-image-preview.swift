import Foundation

@main
enum DesktopImagePreviewTests {
    static func attachment(_ name: String, kind: String = "file") -> Message.Attachment {
        let json = #"{"id":"a","name":"\#(name)","size":1,"kind":"\#(kind)"}"#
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
        print("Desktop image preview passed")
    }
}