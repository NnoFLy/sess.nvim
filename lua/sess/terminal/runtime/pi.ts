import { spawn } from "node:child_process";
import type { ExtensionAPI, ExtensionContext } from "@earendil-works/pi-coding-agent";

export default function (pi: ExtensionAPI) {
    async function report(ctx: ExtensionContext, event: string, reason: string) {
        const helper = process.env.SESS_AGENT_REPORT;
        if (!helper || ctx.mode !== "tui") return;

        const session = ctx.sessionManager;
        const payload = JSON.stringify({
            hook_event_name: event,
            reason,
            cwd: session.getCwd(),
            session_id: session.getSessionId(),
            session_file: session.getSessionFile(),
        });
        await new Promise<void>((done) => {
            const child = spawn(helper, ["pi"], {
                stdio: ["pipe", "ignore", "pipe"],
                timeout: 5000,
            });
            let error = "";
            child.stderr.setEncoding("utf8").on("data", (chunk: string) => {
                if (error.length < 1024) error += chunk.slice(0, 1024 - error.length);
            });
            child.stdin.on("error", () => {});
            child.on("error", (err) => {
                ctx.ui.notify(err.message, "warning");
                done();
            });
            child.on("close", (code) => {
                if (code !== 0 && error) ctx.ui.notify(error.trim(), "warning");
                done();
            });
            child.stdin.end(payload);
        });
    }

    pi.on("session_start", (event, ctx) => report(ctx, "session_start", event.reason));
    pi.on("session_shutdown", (event, ctx) => {
        if (event.reason === "quit") return report(ctx, "session_shutdown", event.reason);
    });
}
