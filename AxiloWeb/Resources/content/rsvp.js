class AxiloRSVPEngine {
    constructor() {
        this.words = [];
        this.currentIndex = 0;
        this.wpm = 300;
        this.isPlaying = false;
        this.timer = null;
        this.onWordUpdate = () => {};
        this.onComplete = () => {};
    }

    loadText(text) {
        this.words = this.tokenize(text);
        this.currentIndex = 0;
    }

    // Ellipsis rules mirror TextTokenizer.swift (version 2): any run of 2+
    // dots or an ellipsis character (…, ⋯, ‥, ︙) is one unit that stays with
    // the word before it — spaced ". . ." included — together with closing
    // quotes/brackets or ?!,;: right after it. It only ends a word when a new
    // word starts right after ("one...two"). Lone closing marks ("”", "»")
    // join the word before; lone opening marks ("«", "“") the word after.
    tokenize(text) {
        const words = [];
        this.sceneBreaks = new Set();
        let pending = null;
        const hasWord = w => /[\p{L}\p{N}]/u.test(w);
        const emit = (word) => {
            if (AxiloRSVPEngine.isTrailingMaterial(word)) {
                const last = words[words.length - 1];
                if (last !== undefined && (!AxiloRSVPEngine.isDotMaterial(word) || hasWord(last))) {
                    words[words.length - 1] = last + word;
                    return;
                }
                if (last === undefined) {
                    pending = (pending || "") + word;
                    return;
                }
            } else if (AxiloRSVPEngine.isOpeningMaterial(word)) {
                pending = (pending || "") + word;
                return;
            } else if (pending === null && words.length > 0 && hasWord(words[words.length - 1])) {
                const cut = AxiloRSVPEngine.leadingEllipsisLength(word);
                if (cut !== null) {
                    const chars = Array.from(word);
                    words[words.length - 1] += chars.slice(0, cut).join("");
                    word = chars.slice(cut).join("");
                }
            }
            if (pending !== null) {
                words.push(pending + word);
                pending = null;
            } else {
                words.push(word);
            }
        };
        // A line of symbols only is a scene break ("* * *", "· · ·"): one
        // word, as in the app (TextTokenizer version 3).
        for (const line of text.trim().split(/\n/)) {
            const parts = line.split(/[\s\u200B]+/).filter(c => c.length > 0)
                .flatMap(c => this.splitOnPunctuation(c));
            if (parts.length >= 2 && parts.every(p => !hasWord(p))) {
                if (pending !== null) { words.push(pending); pending = null; }
                this.sceneBreaks.add(words.length);
                words.push(parts.join(""));
                continue;
            }
            for (const part of parts) emit(part);
        }
        if (pending !== null) words.push(pending);
        return words.map(w => AxiloRSVPEngine.collapseLongDotRuns(w));
    }

    static isDot(c) { return ".․．…⋯‥︙".includes(c); }
    static isEllipsisChar(c) { return "…⋯‥︙".includes(c); }
    static isInvisible(c) { return "​‌‍⁠﻿".includes(c); }
    static isTrailer(c) { return "\"”’'»›)]}?!,;:".includes(c); }
    static isClosingMark(c) { return "”’»›)]}".includes(c); }
    static isOpeningMark(c) { return "“‘«„‹([{¿¡".includes(c); }
    static isFootnote(c) { return "¹²³⁰⁴⁵⁶⁷⁸⁹*†‡".includes(c); }
    static isWordChar(c) { return /[\p{L}\p{N}]/u.test(c); }

    static stripTrailers(chars) {
        const out = chars.slice();
        while (out.length && (this.isTrailer(out[out.length - 1]) || this.isInvisible(out[out.length - 1]))) out.pop();
        return out;
    }

    static isDotMaterial(piece) {
        const chars = this.stripTrailers(Array.from(piece));
        let sawDot = false;
        for (const c of chars) {
            if (this.isDot(c)) sawDot = true;
            else if (!this.isInvisible(c)) return false;
        }
        return sawDot;
    }

    static isTrailingMaterial(piece) {
        if (this.isDotMaterial(piece)) return true;
        const chars = Array.from(piece);
        if (!chars.length || !this.isClosingMark(chars[0])) return false;
        return chars.every(c => this.isTrailer(c) || this.isInvisible(c) || this.isDot(c) || this.isClosingMark(c));
    }

    static isOpeningMaterial(piece) {
        const chars = Array.from(piece);
        return chars.length > 0 && chars.every(c => this.isOpeningMark(c) || this.isInvisible(c));
    }

    static leadingEllipsisLength(word) {
        const chars = Array.from(word);
        let i = 0, dots = 0, hasEllipsis = false;
        while (i < chars.length && (this.isDot(chars[i]) || this.isInvisible(chars[i]))) {
            if (this.isDot(chars[i])) dots++;
            if (this.isEllipsisChar(chars[i])) hasEllipsis = true;
            i++;
        }
        if (!(dots >= 2 || hasEllipsis) || i >= chars.length) return null;
        const next = chars[i];
        return (this.isWordChar(next) || this.isOpeningMark(next)) ? i : null;
    }

    static endsWithEllipsis(word) {
        const chars = this.stripTrailers(Array.from(word));
        let dots = 0;
        while (chars.length && (this.isDot(chars[chars.length - 1]) || this.isInvisible(chars[chars.length - 1]))) {
            const c = chars.pop();
            if (this.isEllipsisChar(c)) return true;
            if (this.isDot(c)) dots++;
        }
        if (dots >= 2) return true;
        if (dots > 0) return false;
        let others = 0;
        while (chars.length && "·‧・。･".includes(chars[chars.length - 1])) { chars.pop(); others++; }
        return others >= 2;
    }

    static collapseLongDotRuns(word) {
        return word.replace(/[.․．]{5,}/g, "...");
    }

    splitOnPunctuation(text) {
        const chars = Array.from(text);
        if (chars.length < 2) return [text];
        const E = AxiloRSVPEngine;
        const result = [];
        let current = "";
        let i = 0;
        const cut = () => { result.push(current); current = ""; };

        while (i < chars.length) {
            const char = chars[i];

            if (char === "-" && chars[i + 1] === "-") {
                current += "--"; cut(); i += 2; continue;
            }
            if (char === "—" || char === "–") {
                current += char; cut(); i += 1; continue;
            }
            if (E.isDot(char)) {
                let j = i, dots = 0, hasEllipsis = false;
                while (j < chars.length) {
                    if (E.isDot(chars[j])) {
                        dots++;
                        if (E.isEllipsisChar(chars[j])) hasEllipsis = true;
                        j++;
                    } else if (E.isInvisible(chars[j]) && j + 1 < chars.length && E.isDot(chars[j + 1])) {
                        j++;
                    } else break;
                }
                if (dots < 2 && !hasEllipsis) { current += char; i++; continue; }
                const before = i > 0 ? chars[i - 1] : null;
                const followsWord = /[\p{L}\p{N}]/u.test(current) && before !== null &&
                    (E.isWordChar(before) || E.isTrailer(before) || E.isFootnote(before));
                current += chars.slice(i, j).join("");
                i = j;
                while (i < chars.length) {
                    const c = chars[i];
                    const closesQuote = (c === "“" || c === "‘") &&
                        !(i + 1 < chars.length && E.isWordChar(chars[i + 1]));
                    if (!(E.isTrailer(c) || E.isInvisible(c) || E.isFootnote(c) || closesQuote)) break;
                    current += c; i++;
                }
                if (!followsWord || i >= chars.length) continue;
                const next = chars[i];
                const startsWord = E.isWordChar(next) || "“‘«„([{".includes(next) ||
                    /\p{Emoji_Presentation}/u.test(next);
                const numberRange = before !== null && /\p{N}/u.test(before) && /\p{N}/u.test(next);
                const shortRun = dots < 3 && !hasEllipsis && i === j;
                if (startsWord && !numberRange && !shortRun) cut();
                continue;
            }
            current += char;
            i++;
        }
        if (current.length > 0) result.push(current);
        return result.filter(w => w.length > 0);
    }

    getPauseMultiplier(word, index = -1) {
        const closingPunctuation = new Set(["\"", "\u201D", "\u2019", "'", ")", "]", "}", "\u201C", "\u2018"]);
        let meaningfulChar = null;
        
        for (let i = word.length - 1; i >= 0; i--) {
            if (!closingPunctuation.has(word[i])) {
                meaningfulChar = word[i];
                break;
            }
        }
        
        const speedFactor = Math.min(1.5, Math.max(0.3, 300 / this.wpm));

        // A scene break: time has passed, so a full stop of about a second.
        if (this.sceneBreaks && this.sceneBreaks.has(index)) {
            const baseMs = 60000 / this.wpm;
            return Math.max(1, 1100 / baseMs);
        }

        // Trailing off: the longest pause, at least 300ms extra (as in the app).
        if (AxiloRSVPEngine.endsWithEllipsis(word)) {
            const baseMs = 60000 / this.wpm;
            return 1.0 + Math.max(1.25, 300 / baseMs);
        }

        if (meaningfulChar) {
            if ([".", "!", "?"].includes(meaningfulChar)) {
                return 1.0 + (0.65 * speedFactor);
            }
            if ([",", ";", ":"].includes(meaningfulChar)) {
                return 1.0 + (0.50 * speedFactor);
            }
            if (["\u2014", "\u2013"].includes(meaningfulChar)) {
                return 1.0 + (0.55 * speedFactor);
            }
            if (word.includes("/")) {
                return 1.0 + (0.50 * speedFactor);
            }
            return 1.0;
        }
        
        if (word.includes("/")) {
            return 1.0 + (0.50 * speedFactor);
        }
        
        return 1.0;
    }

    play() {
        if (this.isPlaying) return;
        this.isPlaying = true;
        this.scheduleNextWord();
    }

    pause() {
        this.isPlaying = false;
        if (this.timer) clearTimeout(this.timer);
    }

    toggle() {
        this.isPlaying ? this.pause() : this.play();
        return this.isPlaying;
    }

    seek(index) {
        this.currentIndex = Math.max(0, Math.min(index, this.words.length - 1));
        this.updateDisplay();
    }

    setWPM(wpm) {
        this.wpm = wpm;
    }

    scheduleNextWord() {
        if (!this.isPlaying) return;

        if (this.currentIndex >= this.words.length) {
            this.pause();
            this.onComplete();
            return;
        }

        this.updateDisplay();

        const baseDelayMs = (60 / this.wpm) * 1000;
        const currentWord = this.words[this.currentIndex] || "";
        const multiplier = this.getPauseMultiplier(currentWord, this.currentIndex);
        const nextDelayMs = baseDelayMs * multiplier;

        this.timer = setTimeout(() => {
            this.currentIndex++;
            this.scheduleNextWord();
        }, nextDelayMs);
    }

    updateDisplay() {
        const word = this.words[this.currentIndex] || "";
        const orp = this.calculateORP(word);
        this.onWordUpdate(word, orp);
    }

    calculateORP(word) {
        const length = word.length;
        let index = 0;
        
        if (length > 1) {
            index = 1; // Always highlight the second letter
        }

        return {
            left: word.substring(0, index),
            center: word.substring(index, index + 1),
            right: word.substring(index + 1)
        };
    }
}
