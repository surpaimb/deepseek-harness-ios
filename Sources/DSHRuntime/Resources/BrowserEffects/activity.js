(() => {
    const glow = document.getElementById("glow");
    const state = new EventTarget();
    state.status = "idle";
    state.history = [];
    state.task = "";
    state.lastResult = null;
    state.execute = async () => { throw new Error("The native host handles webpage approvals."); };
    state.stop = async () => {};
    state.dispose = () => {};

    let panel;
    let motion;
    let attemptedMotion = false;
    let active = false;

    function erase() {
        active = false;
        motion?.pause();
        glow.hidden = true;
        panel?.dispose();
        panel = undefined;
    }

    window.updateDSHBrowserEffects = function (phase, mode) {
        if (!phase) { erase(); return; }
        active = true;
        if (!panel && typeof globalThis.BrowserPanel?.Panel === "function") {
            try {
                state.status = "idle";
                panel = new BrowserPanel.Panel(state, { language: "zh-CN", promptForNextTask: false });
                panel.wrapper.querySelectorAll("button, textarea, input").forEach(control => control.hidden = true);
            } catch { panel?.hide(); }
        }
        if (panel) {
            state.status = phase === "completed" ? "completed" : "running";
            state.lastResult = phase === "completed" ? { success: true } : null;
            state.dispatchEvent(new Event("statuschange"));
            if (phase !== "completed") {
                state.dispatchEvent(new CustomEvent("activity", { detail: { type: "thinking" } }));
            }
            panel.show();
            panel.collapse();
        }
        if (!attemptedMotion && typeof globalThis.BrowserMotion?.Motion === "function") {
            attemptedMotion = true;
            try {
                motion = new BrowserMotion.Motion({ width: window.innerWidth, height: window.innerHeight,
                    borderWidth: 2, glowWidth: 24, borderRadius: 10, mode });
                glow.appendChild(motion.element);
                motion.autoResize(glow);
            } catch { motion = undefined; }
        }
        if (motion) {
            glow.hidden = false;
            motion.start();
        }
    };

    window.dshBrowserEffectsState = () => ({
        active,
        panelVisible: !!panel && panel.wrapper.isConnected,
        motionLoaded: typeof globalThis.BrowserMotion?.Motion === "function",
        motionAvailable: !!motion,
    });
})();
