function appendProse(parent, line) {
    const ticks = /`+/g;
    const runs = Array.from(line.matchAll(ticks));
    const nextByLength = new Map();
    const closing = new Map();
    for (let index = runs.length - 1; index >= 0; index--) {
        const length = runs[index][0].length;
        if (nextByLength.has(length)) closing.set(index, nextByLength.get(length));
        nextByLength.set(length, index);
    }
    let cursor = 0;
    for (let index = 0; index < runs.length; index++) {
        if (!closing.has(index)) continue;
        const start = runs[index];
        index = closing.get(index);
        const end = runs[index];
        parent.append(line.slice(cursor, start.index));
        const code = document.createElement("code");
        code.textContent = line.slice(start.index, end.index + end[0].length);
        parent.append(code);
        cursor = end.index + end[0].length;
    }
    parent.append(line.slice(cursor));
}

const formulaOptions = {
    trust: false,
    throwOnError: false,
    strict: "ignore",
    maxExpand: 300,
    maxSize: 20,
};

window.renderDSHFormula = function (latex, displayMode) {
    katex.render(latex, document.getElementById("reply"), { ...formulaOptions, displayMode });
};

window.renderDSHReply = function (reply) {
    const root = document.getElementById("reply");
    root.replaceChildren();
    let fence = null;
    let code = null;
    for (const line of reply.match(/[^\n]*\n|[^\n]+$/g) || []) {
        const marker = /^ {0,3}(`{3,}|~{3,})([^\n]*)/.exec(line);
        if (fence) {
            code.append(line);
            if (marker && marker[1][0] === fence[0] && marker[1].length >= fence.length && !marker[2].trim()) {
                fence = null;
            }
        } else if (marker) {
            fence = marker[1];
            code = document.createElement("pre");
            code.textContent = line;
            root.append(code);
        } else {
            appendProse(root, line);
        }
    }
    renderMathInElement(root, {
        ...formulaOptions,
        delimiters: [
            { left: "$$", right: "$$", display: true },
            { left: "\\[", right: "\\]", display: true },
            { left: "\\(", right: "\\)", display: false },
            { left: "$", right: "$", display: false },
        ],
    });
};
