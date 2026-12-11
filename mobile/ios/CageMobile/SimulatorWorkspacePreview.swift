// In-memory design preview. Compiled only for the simulator; never pairs a host.
#if targetEnvironment(simulator)
import SwiftUI
import WebKit

enum SimulatorWorkspacePreview {
    final class Preview: NSObject, WKURLSchemeHandler, WKNavigationDelegate {
        func webView(_ webView: WKWebView, start urlSchemeTask: WKURLSchemeTask) {
            guard let url = urlSchemeTask.request.url,
                  let root = Bundle.main.url(forResource: "mobile-ui", withExtension: nil) else {return}
            let file = root.appendingPathComponent(url.path == "/" ? "mobile.html" : String(url.path.dropFirst())).standardizedFileURL
            guard file.path.hasPrefix(root.path + "/"), let data = try? Data(contentsOf: file) else {
                urlSchemeTask.didFailWithError(URLError(.fileDoesNotExist)); return
            }
            let types = ["html": "text/html", "js": "text/javascript", "css": "text/css", "png": "image/png"]
            urlSchemeTask.didReceive(URLResponse(url: url, mimeType: types[file.pathExtension] ?? "application/octet-stream",
                                                 expectedContentLength: data.count, textEncodingName: "utf-8"))
            urlSchemeTask.didReceive(data); urlSchemeTask.didFinish()
        }
        func webView(_ webView: WKWebView, stop urlSchemeTask: WKURLSchemeTask) {}
        func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
                     decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
            decisionHandler(action.request.url?.scheme == "cage-preview" ? .allow : .cancel)
        }
        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {ShareInbox.shared.pageLoaded(webView)}
    }
    static func makeWebView(model: ConnectionModel, id: String) -> (web: WKWebView, delegate: Preview) {
        let delegate = Preview()
        let origin = URL(string: "cage-preview://app/")!
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        config.applicationNameForUserAgent = CageLocale.userAgentApplicationName
        config.setURLSchemeHandler(delegate, forURLScheme: "cage-preview")
        config.userContentController.add(DeviceWebBridge(model: model, id: id, origin: origin), name: "cageDevices")
        config.userContentController.addScriptMessageHandler(ShareBridge(model: model, id: id, origin: origin), contentWorld: .page, name: "cageShare")
        config.userContentController.addUserScript(WKUserScript(source: fixture, injectionTime: .atDocumentStart, forMainFrameOnly: true))
        let view = WKWebView(frame: .zero, configuration: config)
        view.scrollView.contentInsetAdjustmentBehavior = .never
        view.navigationDelegate = delegate
        view.load(URLRequest(url: origin))
        return (view, delegate)
    }

    static let fixture = #"""
    (() => {
      const projects = [{name: "Cage", path: "/示例项目/cage"}, {name: "个人网站", path: "/示例项目/website"}];
      let sequence = 0;
      const uuid = () => "preview-" + (++sequence);
      if (!crypto.randomUUID) crypto.randomUUID = uuid;
      const snapshot = (id, workspace, title, turns = [], usage) => ({id, workspace, title, turns, ...(usage ? {usage} : {}),
        revision: 1, generation: "simulator-preview", updated_at: new Date().toISOString()});
      // Host batch 2 fields: state / waiting_tool / state_since, derived from the last turn.
      const view = session => {
        const last = session.turns.at(-1);
        const state = !last ? "idle" : last.status === "running" ? (last.approval ? "waiting" : "running")
          : last.status === "completed" ? "done" : last.status === "failed" ? "error" : "idle";
        return {...session, state, ...(state === "waiting" ? {waiting_tool: last.approval.tool} : {}), state_since: session.updated_at.replace(/\.\d+Z$/, "Z")};
      };
      const line = (kind, old, next, text) => ({kind, old, new: next, text});
      const changes = {files: [
        {path: "src/LoginForm.tsx", added: 31, removed: 9, binary: false, truncated: false, hunks: [
          {old_start: 41, new_start: 41, lines: [
            line("context", 41, 41, "  return ("),
            line("del", 42, null, "    <div style={{width: 320}}>"),
            line("add", null, 42, "    <div className=\"login-actions\">"),
            line("context", 43, 43, "      <Button primary>登录</Button>"),
            line("add", null, 44, "      <Button>用 Apple 登录</Button>"),
            line("context", 44, 45, "    </div>")]},
          {old_start: 88, new_start: 89, lines: [
            line("context", 88, 89, "export function LoginForm({ onSubmit, compact = false, providers = [\"password\", \"apple\"] }) { // long line scrolls sideways"),
            line("del", 89, null, "  const width = 320;"),
            line("add", null, 90, "  const width = compact ? \"100%\" : 320;")]}]},
        {path: "src/login.css", added: 17, removed: 3, binary: false, truncated: false, hunks: [
          {old_start: 12, new_start: 12, lines: [
            line("del", 12, null, ".actions { width: 320px; }"),
            line("add", null, 12, ".login-actions { display: flex;"),
            line("add", null, 13, "  flex-wrap: wrap; gap: 12px; }")]}]},
        {path: "public/login-hero.png", added: 0, removed: 0, binary: true, truncated: false, hunks: []}],
        added: 48, removed: 12, truncated: false};
      const sessions = [
        snapshot("preview-ui", projects[0].path, "检查移动端界面", [{id: "turn-ui", prompt: "帮我检查移动端的布局和侧栏。",
          text: "这里是示例会话，可以查看消息排版、输入框和项目切换。\n\n你也可以新建会话，输入一条消息查看交互效果。", status: "completed"}]),
        snapshot("preview-approval", projects[0].path, "修复登录页的样式问题", [{id: "turn-approval", prompt: "登录页按钮在小屏上挤在一起了，帮我修一下",
          text: "我看了 `LoginForm.tsx` 和样式文件，问题在按钮组用了固定宽度。我改成了弹性布局。", status: "running",
          tools: [{id: "tool-edit-1", name: "Edit", detail: projects[0].path + "/src/LoginForm.tsx", status: "completed"},
            {id: "tool-edit-2", name: "Edit", detail: projects[0].path + "/src/login.css", status: "completed"},
            {id: "tool-bash", name: "Bash", detail: "npm test -- LoginForm", status: "called"}],
          approval: {id: "approval-demo", tool: "Bash", input: {command: "npm test -- LoginForm", description: "运行登录表单测试"}}}],
          {input: 21480, output: 9720, cache_read: 182000, cache_write: 4096}),
        snapshot("preview-website", projects[1].path, "调整首页排版", [{id: "turn-website", prompt: "看看首页标题的间距。",
          text: "这是第二个项目的示例会话。", status: "completed"}])
      ];
      // Uploads land in memory as binary strings, keyed like the host's ".cage/inbox/<8 hex>-<name>".
      const uploads = new Map(), inbox = new Map();
      const json = (value, status = 200) => new Response(JSON.stringify(value), {status, headers: {"Content-Type": "application/json"}});
      const fail = (text, status) => new Response(text, {status, headers: {"Content-Type": "text/plain"}});
      const mimes = {png: "image/png", jpg: "image/jpeg", jpeg: "image/jpeg", gif: "image/gif", webp: "image/webp"};
      const upload = body => {
        if (body.op === "cancel") {uploads.delete(body.upload_id); return json({ok: true});}
        if (body.op === "start") {
          const id = uuid(), name = (String(body.name).split("/").pop().trim() || "file").replace(/\s+/g, "_");
          uploads.set(id, {name, size: body.size, bytes: ""});
          return json({upload_id: id, chunk_size: 49152});
        }
        const item = uploads.get(body.upload_id);
        if (!item) return fail("上传会话不存在或已结束，请重试", 410);
        if (body.op === "chunk") {
          if (body.offset !== item.bytes.length) return fail("文件分片顺序不匹配，请重试", 409);
          item.bytes += atob(body.data);
          return json({upload_id: body.upload_id, received: item.bytes.length});
        }
        uploads.delete(body.upload_id);
        if (item.bytes.length !== item.size) return fail("文件未完整收到，请重试", 400);
        const path = ".cage/inbox/" + crypto.getRandomValues(new Uint32Array(1))[0].toString(16).padStart(8, "0") + "-" + item.name;
        inbox.set(path, item.bytes);
        return json({path, name: item.name, size: item.size});
      };
      const media = body => {
        const bytes = inbox.get(body.reference), mime = mimes[String(body.reference).split(".").pop().toLowerCase()];
        if (bytes === undefined || !mime) return fail("未找到媒体文件", 404);
        const offset = body.offset || 0;
        return json({size: bytes.length, version: body.reference, mime, data: btoa(bytes.slice(offset, offset + 196608))});
      };
      window.fetch = async (input, options = {}) => {
        const url = new URL(typeof input === "string" ? input : input.url, location.href);
        const path = url.pathname.replace("/api/mobile/cli", "");
        const body = options.body ? JSON.parse(options.body) : null;
        let value;
        if (path === "/projects") value = {host: window.__cageDevices?.devices.find(d => d.id === window.__cageDevices.current)?.name || "模拟器预览", ready: true, uploads: true,
          changes: true, usage: true, states: true, projects};
        else if (path === "/usage") value = {available: true, account_label: "Work", status: "reported",
          five_hour: {used_percentage: 38, resets_at: new Date(Math.round((Date.now() + 2 * 3600e3) / 3600e3) * 3600e3).toISOString()},
          observed_at: new Date().toISOString(), checked_at: new Date().toISOString()};
        else if (path === "/sessions" && !body) value = {sessions: sessions.map(view)};
        else if (path === "/sessions") {
          value = snapshot(uuid(), body.workspace, "新会话"); sessions.unshift(value);
        } else {
          const [, , id, action] = path.split("/");
          value = sessions.find(s => s.id === id);
          if (!value) return new Response("示例会话不存在", {status: 404, headers: {"Content-Type": "text/plain"}});
          // The account inspector expects its own view, not the session; the preview has no accounts to switch.
          if (action === "upload") return upload(body);
          if (action === "media") return media(body);
          if (action === "changes") return json(id === "preview-approval" ? changes : {files: [], added: 0, removed: 0, truncated: false});
          if (action === "account") return new Response(JSON.stringify({supported: false, candidates: [], session: value}), {headers: {"Content-Type": "application/json"}});
          if (action === "metadata") {
            if (body.title !== undefined) value.title = value.custom_title = body.title;
            if (body.pinned !== undefined) value.pinned = body.pinned;
            value.metadata_set = true;
          } else if (action === "delete") {
            sessions.splice(sessions.indexOf(value), 1);
            return new Response(JSON.stringify({ok: true}), {headers: {"Content-Type": "application/json"}});
          } else if (action === "messages") {
            if (!value.custom_title && !value.turns.length) value.title = body.text.slice(0, 30);
            value.turns.push({id: body.request_id, prompt: body.text, status: "completed",
              text: "已收到示例消息。这是模拟器界面预览，没有连接电脑，也没有调用模型。"});
          } else if (action === "approval") {
            const turn = value.turns.at(-1);
            turn.status = "completed"; delete turn.approval;
            turn.text = body.allow ? "示例审批已允许。实际命令不会执行。" : "示例审批已拒绝。";
          } else if (action === "stop") value.turns.at(-1).status = "stopped";
          if (body) {value.revision++; value.updated_at = new Date().toISOString();}
        }
        if (value && Array.isArray(value.turns)) value = view(value);
        return new Response(JSON.stringify(value), {headers: {"Content-Type": "application/json"}});
      };
    })();
    """#
}
#endif
