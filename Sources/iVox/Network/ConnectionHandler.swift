import Darwin
import Foundation
import iVoxKit

// Unix socket 单连接处理：解析协议并分发。

actor ConnectionHandler: SocketConnectionHandler {
    private let queue: PlaybackQueue

    private let config: Config
    private let asrEngine: ASREngine
    private let engine: any TTSProviding
    private let statusProvider: @Sendable () async -> Data?

    init(queue: PlaybackQueue, config: Config, asrEngine: ASREngine, engine: any TTSProviding,
         statusProvider: @escaping @Sendable () async -> Data?) {
        self.queue = queue
        self.config = config
        self.asrEngine = asrEngine
        self.engine = engine
        self.statusProvider = statusProvider
    }

    /// 单连接的防御上限。socket 已 `chmod 0600` 挡住其他用户，但同一 UID 下的野脚本
    /// 仍能连上来：无上限的累积会被撑爆内存（曾有的写法里，`L` 帧长度还会整数溢出崩溃）。
    private nonisolated static let maxHeaderBytes = 64 * 1024
    private nonisolated static let maxBodyBytes = 64 * 1024 * 1024
    private nonisolated static let maxFrameBytes = 32 * 1024 * 1024

    nonisolated func handle(fd: Int32) {
        var buf = [UInt8](repeating: 0, count: 65536)

        // 增量读到第一个换行（首行 header）。流式连接常开，绝不能等 EOF。
        var data = Data()
        var firstNL: Data.Index?
        while firstNL == nil {
            let n = Darwin.read(fd, &buf, buf.count)
            if n <= 0 { break }
            data.append(contentsOf: buf[0..<n])
            if data.count > Self.maxHeaderBytes {
                Log.warn("Socket 接入: 首行超长（\(data.count) 字节），丢弃连接 fd=\(fd)")
                Darwin.close(fd)
                return
            }
            if let idx = data.firstIndex(of: 0x0A) { firstNL = idx }
        }
        Log.info("Socket 接入: fd=\(fd) bytes=\(data.count)")

        guard let nl = firstNL,
              let header = String(data: data[0..<nl], encoding: .utf8)?
                  .trimmingCharacters(in: .whitespaces),
              header.hasPrefix("{") else {
            // 无 header：读到 EOF，走传统整段播报
            guard drainToEOF(fd: fd, into: &data, buf: &buf) else {
                Darwin.close(fd)
                return
            }
            handleTTS(fd: fd, data: data)
            return
        }

        // 流式喂页：连接常开，绝不能等 EOF（首帧之后的帧随到随处理）
        if header.contains("type:stream") {
            handleStream(fd: fd, header: header, leftover: data[(nl + 1)...])
            return
        }

        // 其余请求读完 body 到 EOF 后分发
        guard drainToEOF(fd: fd, into: &data, buf: &buf) else {
            Darwin.close(fd)
            return
        }
        guard let nl2 = data.firstIndex(of: 0x0A) else {
            handleTTS(fd: fd, data: data)
            return
        }
        let body = data[(nl2 + 1)...]
        if header.contains("type:asr") {
            Log.debug("ASR 请求: bytes=\(body.count)")
            handleASR(fd: fd, header: header, body: body)
        } else if header.contains("type:tts") {
            Log.debug("TTS PCM 请求: header=\(header) text_bytes=\(body.count)")
            handleTTSPCM(fd: fd, header: header, body: body)
        } else if header.contains("type:status") {
            Log.debug("状态查询请求")
            handleStatus(fd: fd)
        } else if header.contains("type:skip") {
            handleSkip(fd: fd, header: header)
        } else if header.contains("type:playback") {
            handlePlayback(fd: fd, header: header)
        } else if header.contains("type:quick") {
            handleQuick(fd: fd, header: header)
        } else if header.contains("type:lock") {
            handleScreen(fd: fd, unlock: false)
        } else if header.contains("type:unlock") {
            handleScreen(fd: fd, unlock: true)
        } else {
            handleTTS(fd: fd, data: data)
        }
    }

    /// 读到 EOF。超过 `maxBodyBytes` 视为异常客户端，返回 false（调用方丢弃连接）。
    private nonisolated func drainToEOF(fd: Int32, into data: inout Data, buf: inout [UInt8]) -> Bool {
        while true {
            let n = Darwin.read(fd, &buf, buf.count)
            if n <= 0 { return true }
            data.append(contentsOf: buf[0..<n])
            if data.count > Self.maxBodyBytes {
                Log.warn("Socket 接入: body 超长（>\(Self.maxBodyBytes) 字节），丢弃连接 fd=\(fd)")
                return false
            }
        }
    }

    // MARK: - 流式喂页（一条连接 = 一页）

    /// 流式播报：首帧 `{type:stream,source:x,voice:y}`，其后逐帧原文，`{end}` 收尾，`{cancel}` 撤页。
    ///
    /// **一条连接 = 一页**（一条 assistant 消息）：pi 边生成边念，句子分批到。
    /// 帧里是**原文增量**，切句仍在服务端——`StreamBuffer` 攒到安全边界才抽前缀，
    /// 再走既有的 `cleanText → splitSentences`；客户端不切（切了会破坏清洗的跨行规则）。
    ///
    /// 帧格式：长度帧 `L<字节数>\n` + 正文（正文可含换行、`{end}` 等任意字符，按字节精确切）；
    /// 控制帧 `{end}\n` / `{cancel}\n` 各占一行。
    /// **没发 `{end}` 就断开**（对端崩了、读出错、超时）当作 `{end}`：已生成的内容照念完，
    /// 不制造「念到一半被掐」的新现象。
    private nonisolated func handleStream(fd: Int32, header: String, leftover: Data) {
        defer { Darwin.close(fd) }
        let meta = parseMetaKV(header)
        // 缺省口径与一次性播报相同（见 `parseRequest`）：服务端不猜来源与音色，缺了就走缺省。
        let source = meta["source"] ?? VoiceSource.default
        let voiceID = meta["voice"] ?? config.defaultVoice
        Log.info("流式开始: source=\(source) voice=\(voiceID) fd=\(fd)")

        let page = StreamPage(source: source, voiceID: voiceID)
        var acc = Data()             // 已读到、还没切帧的字节
        var expectBytes: Int?        // 正在消费的长度帧正文还差多少字节；非 nil 时不按行解析
        var sawEnd = false
        var sawCancel = false

        /// 一批已确认安全的原文前缀 → 清洗 → 切句 → 入队（第一批判页，后续批追加到同一页）。
        func emit(_ raw: String) {
            let cleaned = cleanText(raw)
            guard !cleaned.isEmpty else { return }
            let jobs = splitSentences(cleaned).map {
                PlaybackJob(text: $0, voiceID: voiceID, source: source)
            }
            guard !jobs.isEmpty else { return }
            page.chain.hop {
                guard !page.voided else { return }   // 这一页已经作废：剩下的内容不再送
                Log.info("流式入队: source=\(source) 句=\(jobs.count) chars=\(cleaned.count)")
                if let n = page.pageNo {
                    guard await self.queue.appendToPage(n, text: cleaned, jobs: jobs) else {
                        Log.info("流式追加被拒：第\(n)页已不在队列（被掀/全掀/播报已关），这条消息剩下的内容作废")
                        page.voided = true
                        return
                    }
                    return
                }
                guard let n = await self.queue.enqueuePage(text: cleaned, jobs: jobs, isOpen: true) else {
                    page.voided = true   // 播报关着：这一页进不来，后面的也不用试了
                    return
                }
                page.pageNo = n
            }
        }

        /// 消费一段字节。返回 false = 收到控制帧，停止。
        func feed(_ chunk: Data) -> Bool {
            acc.append(chunk)
            // 帧迟迟不完整时也不能让 acc 无限涨
            guard acc.count <= Self.maxBodyBytes else {
                Log.warn("流式连接缓冲超长（\(acc.count) 字节），停止读取")
                return false
            }
            while true {
                // ── 长度帧正文消费中：按剩余字节数精确切，正文可含任意字节（含 \n/{end}）──
                if let need = expectBytes {
                    guard acc.count >= need else { return true }   // 数据不全，等更多
                    let payload = Data(acc.prefix(need))
                    acc.removeFirst(need)
                    expectBytes = nil
                    if let text = String(data: payload, encoding: .utf8), !text.isEmpty {
                        // 增量先攒进 StreamBuffer：只有它确认安全的完整前缀才送去清洗切句
                        for ready in page.buffer.append(text) { emit(ready) }
                    }
                    continue
                }

                guard let nl = acc.firstIndex(of: 0x0A) else { return true }   // 行不完整
                let line = Data(acc[acc.startIndex..<nl])
                acc.removeSubrange(acc.startIndex...nl)

                // 长度帧头："L<n>" → 下一帧是 n 字节自描述正文。L 前缀使其不可能与
                // 控制帧混淆。
                if line.first == 0x4C, let len = parseLengthPrefix(Data(line.dropFirst())) {
                    expectBytes = len
                    continue
                }

                guard let frame = String(data: line, encoding: .utf8) else { continue }
                if frame == "{end}" { sawEnd = true; return false }
                if frame.hasPrefix("{cancel") { sawCancel = true; return false }
                // 认不出的行：忽略
            }
        }

        var finished = !leftover.isEmpty && !feed(leftover)
        if !finished {
            do {
                // 读超时（EAGAIN）不算断流：句间空档超过 10 秒是常事，只有 EOF 才算断（见 SocketReader）
                try SocketReader.readWhile(fd: fd, deadlineSeconds: SocketTimeout.pageStreamDeadline) { feed($0) }
            } catch SocketReader.ReadError.deadlineExceeded {
                Log.warn("流式页超时未收尾（>\(Int(SocketTimeout.pageStreamDeadline))s），按 {end} 收尾")
            } catch {
                Log.warn("流式连接读取出错: \(error)，按 {end} 收尾")
            }
        }

        // 收尾 / 撤页都排在链尾：这一连接前面送来的句子先落地，再动这一页。
        if sawCancel {
            page.chain.hop {
                guard let n = page.pageNo else { return }   // 还没有句子入队：无事可撤
                Log.info("流式取消: 撤第\(n)页")
                await self.queue.cancelPage(n, trigger: .request(source))
            }
        } else {
            if let tail = page.buffer.finish() { emit(tail) }   // 冲尾：没有句末标点的残句也念完
            Log.info("流式结束: \(sawEnd ? "{end}" : "连接断开，按 {end} 收尾")")
            page.chain.hop {
                guard let n = page.pageNo else { return }
                await self.queue.closePage(n)
            }
        }
    }

    /// 解析长度头数字部分（调用方已确认行首为 'L'）；空 / 非数字 / 超限返回 nil。
    /// 先卡位数再算：否则 `L` 跟一长串数字会让 `n * 10` 溢出，直接 trap 崩掉整个守护进程
    /// （而守护进程没有自恢复），这是同 UID 进程最容易踩到的一脚。
    private nonisolated func parseLengthPrefix(_ data: Data) -> Int? {
        guard !data.isEmpty, data.count <= 10 else { return nil }
        var n = 0
        for b in data {
            guard b >= 0x30, b <= 0x39 else { return nil }
            n = n * 10 + Int(b - 0x30)
        }
        return n <= Self.maxFrameBytes ? n : nil
    }

    private nonisolated func handleTTS(fd: Int32, data: Data) {
        defer { Darwin.close(fd) }
        guard let text = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespaces),
              !text.isEmpty else { return }
        // 停止帧 `{type:stop,source:x}`：**已无发送方**（hook.sh interrupt 摘除、ivox quiet
        // 已删除），留这一支是护栏不是死代码——它无换行、走的就是 handleTTS 的正文分支，
        // 少了它，旧脚本或存量 hook 发来的停止帧会被 cleanText 洗一遍**当正文念出来**
        //（"type:stop source claude"），比静默失效更难查。
        if text.hasPrefix("{type:stop"), let end = text.firstIndex(of: "}") {
            let inner = String(text[text.index(text.startIndex, offsetBy: 1)..<end])
            let source = inner.split(separator: ",")
                .first { $0.hasPrefix("source:") }
                .map { String($0.dropFirst("source:".count)) }
            Log.info("收到停止帧，忽略：打断权只归快捷键与 ivox skip（右⌘ 说话 / Ctrl+3 闭嘴 / Opt+Z 译文）(source=\(source ?? "未知") fd=\(fd) bytes=\(data.count))")
            return
        }

        // 曾经这里认一条魔法字符串（`__IVOX_STOP__`）就让整个守护进程 exit(0)——
        // **已删**（2026-10-26）：一句话就能弄死服务、谁都能发，一天被它弄没了三次、
        // 而且退出不留痕（那行日志是事后才补的，历史现场早没了）。
        // 现在要停 daemon 走**正经信号**：读实例锁里的 pid，发 SIGTERM →
        // 走的是信号那条退出路径（有日志、有清理、有退出栈）。
        
        let (source, voiceID, content, isNow) = parseRequest(text, config: config)
        // **服务端不管来源与音色**（2026-11-02）：客户端说是什么就是什么。
        // 缺 voice 是**正常路径**（`ivox speak --voice` 可省 → 走默认音色）；
        // 缺 source 也不拒，只按 default 记一笔，便于事后对账。
        Log.info("请求解析: source=\(source) voice=\(voiceID) raw_chars=\(content.count)")
        Log.debug("请求原始内容: source=\(source) raw=\(logPreview(content))")
        let cleaned = cleanText(content)
        if cleaned.isEmpty {
            Log.info("清洗后为空，跳过")
            return
        }
        let clen = cleaned.count
        let olen = content.count
        if olen > 0 {
            Log.info("清洗: [\(source)] \(olen)字 → \(clen)字 (减少 \((100*(olen-clen))/olen)%)")
        }
        Log.debug("清洗后内容: source=\(source) cleaned=\(logPreview(cleaned))")

        // 切句（合成单位）：整条一次合成会长时间占住播放（且要等整段合成完才出声），
        // 逐句入队才能边合成边播。切句真源只在 Swift 一份（`splitSentences`）。
        let jobs = splitSentences(cleaned).map {
            PlaybackJob(text: $0, voiceID: voiceID, source: source)
        }
        if isNow {
            // 用户自己要求现在念（Opt+Z 译文 / `ivox speak --now`）：**插队**——掐掉在播的、
            // 插到最前面立刻念，其余排队内容一个不丢，念完接着播原来的。
            // 与普通的「只排队」相反：那条是 agent 自动汇报，不该抢麦（否则两个后台会话收尾会
            // 互相掐掉对方的内容）；这条是用户按的，必须立刻响。
            Log.info("用户插队播报: source=\(source) voice=\(voiceID) chars=\(clen) 句=\(jobs.count)")
            Task { await queue.speakUserInitiated(jobs) }
        } else {
            // **一次请求 = 一页**（Claude 那边：一个 MessageDisplay 完整页 = 一次请求）。
            // 队列纯粹先来先进，不分组、不排队次。
            Log.info("队列入队: source=\(source) voice=\(voiceID) chars=\(clen) 句=\(jobs.count)")
            Task { await queue.enqueuePage(text: cleaned, jobs: jobs) }
        }
    }

    /// 跳过请求 `{type:skip,mode:page|all}`：手动打断的命令行入口（`ivox skip`
    /// 及其 `--all`），落到的就是 Ctrl+1 / Ctrl+2 分派的那几个方法。
    /// 两档都**只碰播报、不碰背景音乐**（音乐只归语音输入），故与热键逐字同路径。
    ///
    /// `by`：**请求方自报**的身份（如 "ivox-skip"），记进打断归因——
    /// 「谁打断的」要答得出来，就得有个人报名。
    /// 为什么不查内核里的对端 pid：`ivox skip` 这种发完就退的短命进程，
    /// 等我们读到帧时它早没了（实测 `getsockopt(LOCAL_PEERPID)` 返回 -1），
    /// 查出来是残值更糟。自报是唯一稳的渠道。
    private nonisolated func handleSkip(fd: Int32, header: String) {
        defer { Darwin.close(fd) }
        let kv = parseMetaKV(header)
        let mode = kv["mode"] ?? "page"
        // tag：自检脚本发打断时带上自己的 runId，好把自己的信号从"外部干扰"里择出去——
        // 否则它会被自己的检测抓成噪音，整条用例直接 skip（等于白挂）。
        let tag = kv["tag"].map { " tag=\($0)" } ?? ""
        let who = kv["by"] ?? "未署名"
        let by = kv["by"].map { " by=\($0)" } ?? ""
        Log.info("跳过请求: mode=\(mode)\(tag)\(by)")
        let trigger = InterruptTrigger.request(who)
        Task {
            switch mode {
            case "all":
                await queue.cancelAll(trigger)
            default:
                await queue.skipCurrentPage(trigger)
            }
        }
    }

    /// 播报总开关 `{type:playback,enabled:0|1}`：`ivox playback on/off` 的运行时入口。
    ///
    /// **只碰播报**：热键、划词翻译、微信、Web 控制台一律照常——这正是这个开关
    /// 与 `ivox off`（停整个守护进程）的区别。
    private nonisolated func handlePlayback(fd: Int32, header: String) {
        defer { Darwin.close(fd) }
        let kv = parseMetaKV(header)
        guard let raw = kv["enabled"] else {
            Log.warn("播报开关请求缺 enabled 字段")
            return
        }
        let flag: Bool
        switch raw.lowercased() {
        case "1", "true", "on": flag = true
        case "0", "false", "off": flag = false
        default:
            Log.warn("播报开关请求的 enabled 值看不懂：\(raw)")
            return
        }
        Log.info("播报开关请求: enabled=\(flag)")
        Task { await queue.setEnabled(flag) }
    }

    /// 快速操作的命令行入口（`ivox quick <action>`）：键盘上的 Opt+Q/A/X/S/C 由此获得第二扇门。
    ///
    /// **必须由 daemon 执行，不能在 CLI 进程里做**：这些动作要摸主线程（AppleScript 取
    /// Finder 选中项、`NSPasteboard` 写剪贴板），搬到 CLI 进程里就绕开了 daemon 的主线程，
    /// 也测不到它们与 TTS 合成并发时的行为——而那正是要查的地方。
    private nonisolated func handleQuick(fd: Int32, header: String) {
        defer { Darwin.close(fd) }
        let action = parseMetaKV(header)["action"] ?? "copy-path"
        Log.info("快速操作请求: action=\(action)")
        guard let hotKey = Self.quickHotKeys[action] else {
            Log.warn("快速操作: 未知动作 \(action)")
            return
        }
        // `QuickActionsService` 无实例状态（只有 `static let`），现造一个即可，
        // 省得为了这一个入口把 daemon 里那一份注入进来。
        Task { @MainActor in
            await QuickActionsService().handle(hotKey, at: .zero)
        }
    }

    /// 命令行动作名 → 热键动作。只认这几个，其余一律忽略（别让请求端能触发打断三档）。
    private nonisolated static let quickHotKeys: [String: HotKeyAction] = [
        "terminal": .openTerminal,
        "claude": .openTerminalClaude,
        "codex": .openTerminalCodex,
        "pi": .openTerminalPi,
        "copy-path": .copyPath,
    ]

    private nonisolated func handleASR(fd: Int32, header: String, body: Data) {
        let lang = parseMetaKV(header)["lang"] ?? "zh"

        Task {
            defer { Darwin.close(fd) }
            do {
                let text = try await asrEngine.transcribe(audioData: body, language: lang)
                let result = (text.isEmpty ? "" : text) + "\n"
                _ = result.data(using: .utf8).map { data in
                    data.withUnsafeBytes { raw in
                        Darwin.write(fd, raw.baseAddress, raw.count)
                    }
                }
                Log.info("ASR 识别完成 [\(text.prefix(60))]")
            } catch {
                Log.error("ASR 识别失败: \(error)")
            }
        }
    }

    /// 锁屏 / 解锁（请求-响应）。
    ///
    /// **要回复**：这两件事是「开门」动作，失败必须让人知道——不像 skip/quick 那样
    /// 打完就忘。回一行 JSON：`{"result":"ok"}` 或 `{"result":"failed","error":"…"}`。
    private nonisolated func handleScreen(fd: Int32, unlock: Bool) {
        Task {
            defer { Darwin.close(fd) }
            let result = unlock ? await ScreenControl.unlock() : await ScreenControl.lock()
            let payload: [String: String]
            switch result {
            case .success:
                payload = ["result": "ok"]
            case .failure(let error):
                payload = ["result": "failed", "error": error.errorDescription ?? "未知原因"]
            }
            guard let data = try? JSONSerialization.data(withJSONObject: payload) else { return }
            _ = writeAll(data, to: fd)
        }
    }

    /// 返回守护进程状态 JSON（请求-响应）
    private nonisolated func handleStatus(fd: Int32) {
        let provider = statusProvider
        Task {
            defer { Darwin.close(fd) }
            if let json = await provider() {
                _ = writeAll(json, to: fd)
            }
        }
    }

    /// 合成 TTS 并将 PCM 分块写回客户端（请求-响应，不播放、不入队）
    private nonisolated func handleTTSPCM(fd: Int32, header: String, body: Data) {
        let meta = parseMetaKV(header)
        // 同上：服务端不管来源与音色，缺了用缺省（客户端该带全）。
        let sourceID = meta["source"] ?? VoiceSource.default
        let voiceID = meta["voice"] ?? config.defaultVoice

        let text = String(data: body, encoding: .utf8)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let cleaned = cleanText(text)
        guard !cleaned.isEmpty else {
            _ = writeAll(StreamFrame.end, to: fd)
            Darwin.close(fd)
            return
        }

        Task {
            defer { Darwin.close(fd) }
            do {
                let stream = await engine.synthesizeStream(text: cleaned, voiceID: voiceID, trace: nil)
                var total = 0
                var ok = true
                for try await pcm in stream {
                    if !writeAll(StreamFrame.chunk(pcm), to: fd) {
                        ok = false
                        Log.warn("TTS PCM 写入失败，客户端断开，终止合成")
                        break
                    }
                    total += pcm.count
                }
                if ok {
                    _ = writeAll(StreamFrame.end, to: fd)
                    Log.info("TTS PCM 完成: source=\(sourceID) voice=\(voiceID) bytes=\(total) chars=\(cleaned.count)")
                }
            } catch {
                Log.error("TTS PCM 合成失败: \(error)")
                _ = writeAll(StreamFrame.end, to: fd)
            }
        }
    }

    /// 解析一次性播报请求：`{source:x,voice:y,now:1}` + 正文。
    ///
    /// **来源与音色是客户端的事，服务端不猜、不管**（2026-11-02）：给了就用给的，
    /// 没给就用缺省接着念。`source` 客户端必填（`ivox speak` 在命令行上把住这道），
    /// `voice` 可省——省了走默认音色。各端通常自己在配置里查好音色再带上。
    nonisolated private func parseRequest(_ text: String, config: Config) -> (source: String, voiceID: String, content: String, isNow: Bool) {
        guard text.hasPrefix("{"), let end = text.firstIndex(of: "}") else {
            return (VoiceSource.default, config.defaultVoice, text, false)
        }
        let kv = parseMetaKV(String(text[...end]))
        // now：用户自己要求现在念（Opt+Z 译文 / `ivox speak --now`）→ **插队**，不是排队。
        // 与 source 无关：Opt+Z 走这条路，自检也要能压到它，否则「唯一一条机器借道」的路径
        // 永远没有自动化回归保护。
        let source = kv["source"] ?? VoiceSource.default
        let voiceID = kv["voice"] ?? config.defaultVoice
        return (source, voiceID, String(text[text.index(after: end)...]), kv["now"] != nil)
    }
    nonisolated private func oneLine(_ value: String) -> String {
        value.replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\r", with: " ")
    }

    /// 日志里只回显前 2000 字：TTS 仍拿全文，但超长回复不再往日志里灌几十万字符的 DEBUG 行
    nonisolated private func logPreview(_ value: String) -> String {
        let limit = 2000
        guard value.count > limit else { return oneLine(value) }
        return oneLine(String(value.prefix(limit))) + "…（共 \(value.count) 字，日志已截断）"
    }
}

/// 单连接内的队列操作串行链：让入队 / `{end}` / `{cancel}` 严格按**帧序**落地。
/// 原先各处各自 `Task {}`，落到 PlaybackQueue 的顺序全凭调度器——实测 `{end}` 的 Task
/// 抢在同一连接后一个入队 Task 之前执行，迟到的入队又把已经收尾的轮次打开且再无人关，
/// 管道永久停在「等新 job」（/health 恒 playing=true、queued=0，看门狗与 drain 都够不着）。
/// `hop` 只在连接自己的读取线程（`handle` → `feed`）调用，故无需同步。
private final class StreamOpChain {
    private var tail: Task<Void, Never>?

    func hop(_ op: @escaping @Sendable () async -> Void) {
        let prev = tail
        tail = Task {
            if let prev { _ = await prev.value }
            await op()
        }
    }
}

/// 一条流连接的状态：**一条连接 = 一页**。
///
/// `pageNo` / `voided` 只在串行链上读写（见 `StreamOpChain`），所以不需要锁。
private final class StreamPage: @unchecked Sendable {
    let source: String
    let voiceID: String
    /// 原文增量缓冲：攒到安全边界才吐出可播报的前缀。
    let buffer = StreamBuffer()
    let chain = StreamOpChain()
    /// 这一页的页号：第一批句子入队时资料室给的。
    var pageNo: Int?
    /// 这一页已经作废（被掀 / 全掀 / 播报关着）：后续句子不再送。
    var voided = false

    init(source: String, voiceID: String) {
        self.source = source
        self.voiceID = voiceID
    }
}
