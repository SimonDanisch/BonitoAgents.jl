// The break screen of one window (screen.jl). The server says what to show
// (`state`: {phase, title, message, left, until, saver}, `left` in seconds from
// when it was sent) and hears when the window is used, when the cat was petted
// often enough to skip the break, and when it got enough fish to put it off.
//
// A modal <dialog> does the blocking: the browser keeps it above everything and
// makes the whole page behind it unusable, whatever is added there meanwhile.

import {run} from './screensaver.js';

const PETS = 5;
const FISH = 3;
// The screensaver starts once the mouse has rested this long.
const REST_MS = 7000;

const MESSAGES = ['Stand up and stretch.', 'Look out of the window for a while.', 'Get yourself a glass of water.',
    'Walk a few steps.', 'Close your eyes and take ten slow breaths.', 'Roll your shoulders, then your neck.'];
// What the cat says after each pet; the last one is said on its way out.
const PURRS = ['Purr.', 'Purrrr. A bit to the left.', 'Mrrrow!', 'Purrrrrrr.', 'Fine. Your keyboard is warm now.'];
const FACES = ['🐈', '😺', '😸', '😽', '😻'];

function el(tag, className, text = '') {
    const node = document.createElement(tag);
    if (className) node.className = className;
    node.textContent = text;
    return node;
}

const clock = seconds => {
    const s = Math.max(0, Math.ceil(seconds)), h = Math.floor(s / 3600), m = Math.floor(s / 60) % 60;
    const two = n => String(n).padStart(2, '0');
    return h ? `${h}:${two(m)}:${two(s % 60)}` : `${m}:${two(s % 60)}`;
};

export class BreakScreen {
    constructor(root, state, act) {
        this.act = act;
        this.root = root;
        this.build();
        state.on(value => this.show(value));
        this.show(state.value);
        this.reportUse();
    }

    send(action, value = null) { this.act.notify([action, value]); }

    // The server counts work from this: at most one message every 20 seconds.
    reportUse() {
        let last = 0;
        const used = () => {
            if (Date.now() - last < 20000 || !this.root.isConnected) return;
            last = Date.now();
            this.send('active', -new Date().getTimezoneOffset());
        };
        for (const name of ['pointermove', 'pointerdown', 'keydown', 'wheel', 'touchmove'])
            window.addEventListener(name, used, {passive: true, capture: true});
        used();
    }

    build() {
        const d = this.dialog = el('dialog', 'bt-break');
        d.tabIndex = -1;
        d.setAttribute('aria-label', 'Break');
        d.setAttribute('closedby', 'none');
        // Everything is on the stage, since a dialog itself can't go full screen.
        this.stage = el('div', 'bt-break-stage');
        this.full = el('button', 'bt-break-full', 'Full screen');
        this.full.type = 'button';
        this.full.addEventListener('click', () => this.goFullscreen());
        const text = el('div', 'bt-break-text');
        text.append(this.title = el('div', 'bt-break-title'), this.left = el('div', 'bt-break-left'),
                    this.until = el('div', 'bt-break-until'), this.message = el('div', 'bt-break-message'));
        this.cat = el('button', 'bt-break-cat');
        this.cat.type = 'button';
        this.cat.append(this.face = el('span'));
        this.field = el('div', 'bt-break-field');
        this.field.append(el('div', 'bt-break-keyboard'), this.cat);
        const foot = el('div', 'bt-break-foot'), buttons = el('div', 'bt-break-buttons');
        this.says = el('div', 'bt-break-says');
        this.says.setAttribute('role', 'status');
        this.petButton = el('button', 'bt-break-pet');
        this.fishButton = el('button', 'bt-break-fish');
        for (const b of [this.petButton, this.fishButton]) b.type = 'button';
        buttons.append(this.petButton, this.fishButton);
        foot.append(this.says, buttons);
        this.stage.append(text, this.field, foot, this.full);
        d.append(this.stage);
        for (const name of ['pointerdown', 'keydown']) d.addEventListener(name, () => this.wake());
        // A resting mouse gets a move of its own when what is below it changes.
        let at = '';
        d.addEventListener('pointermove', e => {
            const here = `${e.clientX},${e.clientY}`;
            if (at && here !== at) this.wake();
            at = here;
        });
        this.cat.addEventListener('click', () => this.pet());
        this.petButton.addEventListener('click', () => this.pet());
        this.fishButton.addEventListener('click', () => this.feed());
        // Nothing gets out: not Escape, and no key to a shortcut of the page.
        d.addEventListener('cancel', e => e.preventDefault());
        for (const name of ['keydown', 'keyup', 'keypress']) d.addEventListener(name, e => {
            if (e.key === 'Escape') e.preventDefault();
            e.stopPropagation();
        });
        // A browser may close a dialog on a second Escape all the same.
        d.addEventListener('close', () => { if (this.running) this.openDialog(); });
        this.soon = el('div', 'bt-break-soon');
        this.soon.setAttribute('role', 'status');
        this.soon.hidden = true;
        this.root.append(d, this.soon);
    }

    show(value) {
        this.value = value;
        this.ends = performance.now() + 1000 * (value.left || 0);
        this.soon.hidden = value.phase !== 'soon';
        // The clock runs only while there is something to count.
        clearInterval(this.ticker);
        if (value.phase !== 'none') this.ticker = setInterval(() => this.tick(), 250);
        if (value.phase !== 'break') {
            this.close();
            if (value.phase === 'soon') this.tick();
            return;
        }
        if (this.running !== value.key) {
            this.running = value.key;
            this.pets = this.fish = 0;
            this.face.textContent = FACES[0];
            this.field.style.setProperty('--at', '0.5');
            this.title.textContent = value.title;
            this.until.textContent = `until ${value.until}`;
            this.message.textContent = value.message || MESSAGES[Math.floor(Math.random() * MESSAGES.length)];
            this.says.textContent = 'The cat has taken your keyboard. Your agents go on working.';
            this.label();
        }
        this.openDialog();
        this.wake();
        this.tick();
    }

    openDialog() {
        if (this.dialog.open || !this.dialog.isConnected) return;
        this.before = document.activeElement;
        this.dialog.showModal();
        // On the dialog, not on the cat: whoever is typing must not pet it by accident.
        this.dialog.focus();
    }

    close() {
        if (!this.running) return;
        this.running = null;
        clearInterval(this.ticker);
        clearTimeout(this.resting);
        this.stopSaver();
        if (document.fullscreenElement === this.stage) document.exitFullscreen();
        this.dialog.close();
        if (this.before?.isConnected) this.before.focus();
        this.before = null;
    }

    tick() {
        const left = (this.ends - performance.now()) / 1000;
        if (this.running) this.left.textContent = clock(left);
        else this.soon.textContent = `🐈 ${this.value.title} in ${clock(left)}`;
        if (left > -3) return;
        // Over, also when the server can't say so just now.
        clearInterval(this.ticker);
        this.close();
        this.soon.hidden = true;
    }

    // ── the screensaver ─────────────────────────────────────────────────────

    // Someone moved: the break screen is back, until the mouse rests again.
    wake() {
        this.stopSaver();
        clearTimeout(this.resting);
        if (this.running && this.value.saver) this.resting = setTimeout(() => this.startSaver(), REST_MS);
    }

    startSaver() {
        if (!this.running || this.canvas) return;
        this.canvas = el('canvas', 'bt-break-canvas');
        this.stage.prepend(this.canvas);
        this.stage.classList.add('bt-break-saving');
        this.stopDrawing = run(this.value.saver, this.canvas);
    }

    stopSaver() {
        if (!this.canvas) return;
        this.stopDrawing();
        this.stage.classList.remove('bt-break-saving');
        this.canvas.remove();
        this.canvas = null;
    }

    // Browsers want a click for it, so a break can't do this by itself.
    async goFullscreen() {
        try {
            await this.stage.requestFullscreen();
        } catch (e) {
            console.warn('no full screen for the break:', e.message);
        }
        if (this.value.saver) this.startSaver();
    }

    // ── getting past the cat ────────────────────────────────────────────────

    label() {
        const more = PETS - this.pets, fish = FISH - this.fish;
        this.petButton.textContent = `Pet the cat to skip this break (${more} more)`;
        this.fishButton.textContent = `🐟 Give it a fish for 5 more minutes (${fish} more)`;
        this.cat.setAttribute('aria-label', `Pet the cat, ${more} more to skip this break`);
    }

    float(what) {
        const node = el('div', 'bt-break-float', what);
        this.field.append(node);
        node.addEventListener('animationend', () => node.remove());
    }

    // It hops a bit aside, always in full view and easy to hit.
    hop() {
        const at = Number(this.field.style.getPropertyValue('--at'));
        const next = 0.08 + 0.84 * Math.random();
        this.field.style.setProperty('--at', String(Math.abs(next - at) < 0.2 ? (at < 0.5 ? at + 0.3 : at - 0.3) : next));
        this.cat.classList.remove('bt-break-hop');
        void this.cat.offsetWidth;           // so the same animation starts again
        this.cat.classList.add('bt-break-hop');
        this.cat.addEventListener('animationend', () => this.cat.classList.remove('bt-break-hop'), {once: true});
    }

    pet() {
        if (!this.running) return;
        this.float('❤️');
        this.says.textContent = PURRS[this.pets];
        this.face.textContent = FACES[this.pets % FACES.length];
        this.pets += 1;
        this.sleepyAgain();
        if (this.pets >= PETS) { this.leave('skip'); return; }
        this.hop();
        this.label();
    }

    feed() {
        if (!this.running) return;
        this.float('🐟');
        this.fish += 1;
        this.face.textContent = '😋';
        this.says.textContent = this.fish >= FISH ? 'It takes the fish and will be back in 5 minutes.' : 'Nom nom. It looks at you.';
        this.sleepyAgain();
        if (this.fish >= FISH) { this.leave('postpone'); return; }
        this.label();
    }

    // Leaving it alone for a while starts it over.
    sleepyAgain() {
        clearTimeout(this.sleepy);
        this.sleepy = setTimeout(() => {
            if (!this.running) return;
            this.pets = this.fish = 0;
            this.face.textContent = FACES[0];
            this.says.textContent = 'The cat fell asleep on your keyboard again.';
            this.label();
        }, 15000);
    }

    // The window is free at once; the server frees the others.
    leave(action) {
        clearTimeout(this.sleepy);
        this.send(action);
        this.close();
    }
}
