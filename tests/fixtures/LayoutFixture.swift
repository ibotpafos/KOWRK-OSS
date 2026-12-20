
extension WorkspaceStore {
    // Appended only to the isolated QA sources by desktop-layout.py.
    func runLayoutFixture() {
        let me = Person(id: "layout-owner", name: "Layout QA", online: true, last_seen: nil)
        let peer = Person(id: "layout-peer", name: "Peer QA", online: true, last_seen: nil)
        let id = "layout-chat"
        user = me
        connected = true
        initialized = true
        selected = id
        conversations = [Conversation(id: id, title: peer.name, kind: "direct", call_active: false,
                                      peer_read: 0, peer_id: peer.id, unread: 2, updated_at: 0)]
        let base = Int64(Date().timeIntervalSince1970)
        func message(_ index: Int) -> Message {
            let line = "Проверка пересчёта размеров разметки во время переноса строки. "
            let phrase = String(repeating: line, count: index % 4 + 1)
            return Message(seq: Int64(index), conversation_id: id, client_id: "message-\(index)",
                           sender: index % 2 == 0 ? me : peer, kind: "text", text: "layout-\(index)\n\(phrase)",
                           attachment: nil, checklist: nil, created_at: base + Int64(index * 42))
        }
        histories[id] = History(messages: (2...59).map(message), loaded: true)
        pending = [.init(id: message(60).client_id, conversation: id, text: "pending", kind: "text", waveform: nil)]
        merge([message(60)], into: id)
        precondition(pending.isEmpty, "Appending an acknowledged message must clear its pending entry")
        merge([message(1), message(59)], into: id)
        precondition(histories[id]?.messages.map(\.seq) == Array(1...60), "Older pages must stay sorted without duplicates")

        Task { @MainActor in
            await exerciseImagePreview()
            await WorkspaceCall().exerciseScreenStopWithoutTransport()
            try? await Task.sleep(for: .milliseconds(550))
            guard let window = NSApp.windows.first(where: { $0.identifier?.rawValue == "workspace" }) ?? NSApp.windows.first
            else { fatalError("Workspace window unavailable") }
            precondition(window.title == "Коврик", "Unexpected workspace title")
            for index in 61...260 {
                notice = index % 2 == 0 ? "Собеседник уже участвует в звонке" : nil
                conversations[0].call_active = index % 3 == 0
                conversations[0].unread = index % 4 == 0 ? 3 : 0
                merge([message(index)], into: id)
                if index % 9 == 0 { histories[id]?.focusSequence = Int64(index - 14) }
                setDraft(index % 5 < 2 ? "Строка черновика\nВторая строка\nПоследняя строка" : "", in: id)
                if index % 17 == 0 { startReply(message(index - 1)) }
                if index % 17 == 4 { reply[id] = nil }
                if index % 4 == 0 {
                    let large = (index / 4) % 2 == 0
                    window.setContentSize(NSSize(width: large ? 1500 : 790, height: large ? 890 : 535))
                }
                try? await Task.sleep(for: .milliseconds(24))
            }
            try? await Task.sleep(for: .milliseconds(800))
            let summary = "Scroll state writes: total=\(LayoutWriteProbe.total) insideAppKitLayout=\(LayoutWriteProbe.inside)\n"
            FileHandle.standardOutput.write(Data(summary.utf8))
            guard LayoutWriteProbe.total > 0, LayoutWriteProbe.inside == 0 else { exit(3) }
            await exerciseThumbnailSignOut()
            print("PASS 200 layout transitions; history append and preview cleanup passed")
            NSApp.terminate(nil)
        }
    }

    private func exerciseImagePreview() async {
        let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 2, pixelsHigh: 2,
                                      bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                      colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
        bitmap.setColor(.red, atX: 0, y: 0)
        let data = bitmap.representation(using: .png, properties: [:])!
        let attachment = Message.Attachment(id: "layout-image", name: "photo.png",
                                            size: Int64(data.count), kind: "file", waveform: nil)
        let source = completeImageDownload(attachment, data: data)
        defer { try? FileManager.default.removeItem(at: source) }
        let deadline = ContinuousClock.now + .seconds(3)
        while images[attachment.id] == nil && ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(10))
        }
        precondition(images[attachment.id] != nil && !FileManager.default.fileExists(atPath: source.path),
                     "A thumbnail must not retain its downloaded original")
        filePreview = attachment
        let preview = completeImageDownload(attachment, data: data)
        defer { try? FileManager.default.removeItem(at: preview) }
        precondition(previewURL(attachment) == preview && FileManager.default.fileExists(atPath: preview.path),
                     "Keep the original only while Quick Look uses it")
        filePreview = nil
        closePreview()
        precondition(images[attachment.id] != nil && !FileManager.default.fileExists(atPath: preview.path),
                     "Dismissing Quick Look must delete the original but keep the thumbnail")
    }

    private func completeImageDownload(_ attachment: Message.Attachment, data: Data) -> URL {
        let id = UUID().uuidString
        let url = FileManager.default.temporaryDirectory.appending(path: "\(id).png")
        try! data.write(to: url)
        downloads[id] = Download(url: url, voice: nil, preview: attachment, transcription: nil)
        let event = try! JSONDecoder().decode(CoreEvent.self, from: Data(
            #"{"type":"downloaded","request_id":"\#(id)"}"#.utf8))
        finishDownload(event)
        return url
    }

    private func exerciseThumbnailSignOut() async {
        let attachment = Message.Attachment(id: "layout-signout", name: "photo.png",
                                            size: 0, kind: "file", waveform: nil)
        let source = completeImageDownload(attachment, data: Data())
        precondition(downloads.values.contains { $0.preview?.id == attachment.id })
        let signOut = try! JSONDecoder().decode(CoreEvent.self, from: Data(#"{"type":"session"}"#.utf8))
        consume(signOut)
        await withCheckedContinuation { continuation in
            Self.thumbnailQueue.async {
                DispatchQueue.main.async { continuation.resume() }
            }
        }
        precondition(!FileManager.default.fileExists(atPath: source.path) && images.isEmpty && failedImages.isEmpty,
                     "Finishing a thumbnail after sign-out must not restore images or leave temporary files")
    }
}

@MainActor
enum LayoutWriteProbe {
    static var total = 0
    static var inside = 0

    static func sample() {
        total += 1
        if Thread.callStackSymbols.contains(where: {
            $0.contains("NSHostingViewC6layout") || $0.contains("NSHostingViewC17updateConstraints") ||
                $0.contains("layoutSubtreeIfNeeded") || $0.contains("updateConstraintsForSubtreeIfNeeded")
        }) { inside += 1 }
    }
}
