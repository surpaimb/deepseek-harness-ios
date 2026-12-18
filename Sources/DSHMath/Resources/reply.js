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

function inlineDollarDelimiter(reply) {
    let code = 0xf0000;
    let delimiter = String.fromCodePoint(code);
    if (reply.includes(delimiter)) {
        const characters = new Set(reply);
        while (characters.has(delimiter)) delimiter = String.fromCodePoint(++code);
    }
    return delimiter;
}

function markInlineDollars(root, delimiter) {
    const adjacentWord = /^[A-Za-z0-9`\\]$/;
    root.normalize();
    for (const node of [...root.childNodes]) {
        if (node.nodeType !== Node.TEXT_NODE) continue;
        const text = node.data;
        const markers = /\\[\s\S]|\$+/g;
        const segments = [];
        let opening = -1;
        let cursor = 0;
        for (const match of text.matchAll(markers)) {
            const marker = match[0];
            if (marker.startsWith("\\")) {
                if ("()[]".includes(marker[1])) opening = -1;
                continue;
            }
            if (marker.length !== 1) {
                opening = -1;
                continue;
            }
            const index = match.index;
            // An amount or formula can start with a dollar before a word, but cannot end there.
            if (opening !== -1 && !adjacentWord.test(text[index + 1] ?? "")) {
                const latex = text.slice(opening + 1, index);
                if (latex.trim()) {
                    segments.push(text.slice(cursor, opening), delimiter, latex, delimiter);
                    cursor = index + 1;
                    opening = -1;
                    continue;
                }
            }
            opening = adjacentWord.test(text[index - 1] ?? "") ? -1 : index;
        }
        if (cursor !== 0) {
            segments.push(text.slice(cursor));
            node.data = segments.join("");
        }
    }
}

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
    // Keep every delimiter in the same KaTeX pass so reply-local macros follow source order.
    const inlineDollar = inlineDollarDelimiter(reply);
    const restoreDollars = (text) => text.replaceAll(inlineDollar, "$");
    markInlineDollars(root, inlineDollar);
    renderMathInElement(root, {
        ...formulaOptions,
        preProcess: restoreDollars,
        delimiters: [
            { left: "$$", right: "$$", display: true },
            { left: "\\[", right: "\\]", display: true },
            { left: "\\(", right: "\\)", display: false },
            { left: inlineDollar, right: inlineDollar, display: false },
        ],
    });
    for (const node of root.childNodes) {
        if (node.nodeType === Node.TEXT_NODE) node.data = restoreDollars(node.data);
    }
};
