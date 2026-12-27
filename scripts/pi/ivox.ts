import type { ExtensionAPI } from "@earendil-works/pi-coding-agent";
import { createConnection, type Socket } from "node:net";
import { readFileSync } from "node:fs";
import { homedir } from "node:os";
import { join } from "node:path";

/**
 * iVox TTS extension for pi coding agent。
 *
 * 只干一件事：**边生成边念**。一条 assistant message = 一页 = 一条连接：
 * message_start 开连接，message_update 把原文增量（text_delta）原样转发，
 * message_end 发 `{end}` 收尾（这条消息被打断则发 `{cancel}` 撤掉这一页）。
 *
 * 不切句、不攒缓冲、不兜底重念：切句与清洗在服务端
 * （StreamBuffer → cleanText → splitSentences），客户端切会破坏清洗的跨行规则。
 * 守护进程没开就闭嘴。
 *
 * 代价：中断只撤**正在生成的那一页**，本轮已经念完的页照念
 * （要立刻闭嘴用 `ivox skip --all`）。
 */

const SOCKET_PATH = join(homedir(), ".config", "ivox", "ivox.sock");
const CONFIG_PATH = join(homedir(), ".config", "ivox", "config.toml");

/** 从 config.toml 的 [playback.sourceVoices] 里取某个来源的音色 id。 */
export function voiceFor(source: string): string {
  let text = "";
  try {
    text = readFileSync(CONFIG_PATH, "utf8");
  } catch {
    return "";
  }
  const table: Record<string, string> = {};
  let inSection = false;
  for (const raw of text.split("\n")) {
    const line = raw.trim();
    if (line.startsWith("[") && line.endsWith("]")) {
      inSection = line === "[playback.sourceVoices]";
      continue;
    }
    if (!inSection || !line || line.startsWith("#")) continue;
    const m = /^([A-Za-z0-9_.-]+)\s*=\s*"([^"]*)"/.exec(line);
    if (m) table[m[1]] = m[2];
  }
  return table[source] || table["default"] || "";
}

export default function (pi: ExtensionAPI) {
  /** 当前这一页的连接（一条连接 = 一页；上一条没关干净就先拆掉）。 */
  let sock: Socket | null = null;

  const hasUI = (ctx: unknown) =>
    (ctx as { hasUI?: boolean } | undefined)?.hasUI !== false;

  function openPage() {
    sock?.destroy();
    const s = createConnection(SOCKET_PATH);
    s.on("error", () => {
      if (sock === s) sock = null; // 守护进程没开：闭嘴，不出声
    });
    // 查不到音色就不带 voice（服务端走默认音色）
    const voice = voiceFor("pi");
    s.write(`{type:stream,source:pi${voice ? `,voice:${voice}` : ""}}\n`);
    sock = s;
  }

  // 长度帧 L<字节数>\n<正文>：正文可含换行、{end} 等任意字符，服务端按字节精确切。
  function send(text: string) {
    if (!sock) return;
    sock.write(`L${Buffer.byteLength(text, "utf8")}\n`);
    sock.write(text);
  }

  pi.on("message_start", (event: unknown, ctx: unknown) => {
    if (!hasUI(ctx)) return;
    const msg = (event as { message?: { role?: string } }).message;
    if (msg?.role !== "assistant") return;
    openPage();
  });

  pi.on("message_update", (event: unknown, ctx: unknown) => {
    if (!hasUI(ctx) || !sock) return;
    const ame = (event as { assistantMessageEvent?: { type?: string; delta?: string } })
      .assistantMessageEvent;
    if (ame?.type !== "text_delta" || typeof ame.delta !== "string") return;
    send(ame.delta);
  });

  pi.on("message_end", (event: unknown, ctx: unknown) => {
    if (!hasUI(ctx)) return;
    const msg = (event as { message?: { role?: string; stopReason?: string } }).message;
    if (msg?.role !== "assistant") return;
    const s = sock;
    sock = null;
    s?.end(msg.stopReason === "aborted" ? "{cancel}\n" : "{end}\n");
  });
}
