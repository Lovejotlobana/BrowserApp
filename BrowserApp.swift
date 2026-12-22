    private func exportBlobVideo(url: URL) async throws -> URL {
        let js = """
        const maxBytes = 150 * 1024 * 1024;
        try {
            const res = await fetch(blobUrl);
            const blob = await res.blob();
            if (!blob || blob.size === 0) {
                return JSON.stringify({ error: "Blob is empty or MSE stream." });
            }
            if (blob.size > maxBytes) {
                return JSON.stringify({ error: "Blob video is too large." });
            }
            const dataUrl = await new Promise((resolve, reject) => {
                const reader = new FileReader();
                reader.onload = () => resolve(String(reader.result || ""));
                reader.onerror = () => reject(new Error("Failed to read blob."));
                reader.readAsDataURL(blob);
            });
            return JSON.stringify({
                dataUrl: dataUrl,
                mime: (blob.type || "video/mp4").toLowerCase(),
                size: blob.size
            });
        } catch (err) {
            return JSON.stringify({ error: String(err && err.message ? err.message : err) });
        }
        """

        let raw = try await webView.callAsyncJavaScript(
            js,
            arguments: ["blobUrl": url.absoluteString],
            in: nil,
            contentWorld: .page
        )

        guard let jsonString = raw as? String,
              let jsonData = jsonString.data(using: .utf8),
              let dict = try JSONSerialization.jsonObject(with: jsonData) as? [String: Any] else {
            throw NSError(
                domain: "BrowserApp",
                code: 3302,
                userInfo: [NSLocalizedDescriptionKey: "Blob export returned an unreadable response."]
            )
        }

        if let errText = dict["error"] as? String, !errText.isEmpty {
            throw NSError(
                domain: "BrowserApp",
                code: 3302,
                userInfo: [NSLocalizedDescriptionKey: errText]
            )
        }

        guard let dataUrl = dict["dataUrl"] as? String,
              let comma = dataUrl.firstIndex(of: ",") else {
            throw NSError(
                domain: "BrowserApp",
                code: 3302,
                userInfo: [NSLocalizedDescriptionKey: "Blob is a live stream and cannot be exported as a file."]
            )
        }

        let base64 = String(dataUrl[dataUrl.index(after: comma)...])
        guard let data = Data(base64Encoded: base64, options: .ignoreUnknownCharacters), !data.isEmpty else {
            throw URLError(.cannotDecodeRawData)
        }

        let sizeVal = (dict["size"] as? NSNumber)?.int64Value ?? Int64(data.count)
        expectedBytes = sizeVal
        downloadedBytes = Int64(data.count)

        let mime = (dict["mime"] as? String) ?? "video/mp4"
        let ext = mime.contains("mov") || mime.contains("quicktime") ? "mov" : (mime.contains("webm") ? "webm" : "mp4")
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("blob_video.\(ext)")
        try? FileManager.default.removeItem(at: file)
        try data.write(to: file, options: .atomic)
        return file
    }
