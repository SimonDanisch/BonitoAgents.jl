// The break planner (pane.jl `Planner`). The server sends the plan as data
// (`data`: the next seven days with their work hours and breaks, the rules, what
// comes next) and gets the user's changes back on one channel (`act`, as
// [action, id, value]). Times are minutes after midnight.

import {run} from './screensaver.js';

const WEEKDAYS = ['Mo', 'Tu', 'We', 'Th', 'Fr', 'Sa', 'Su'];
const SAVERS = [['', 'Off'], ['aurora', 'Northern lights'], ['stars', 'Stars'], ['cat', 'Cat']];
const PRESETS = [['lunch', 'Lunch', '12:30 for 45 min'], ['regular', 'Every 50 min', '10 min after 50 min of work'],
    ['pomodoro', 'Pomodoro', '5 min after 25 min of work, every 4th one 20 min'],
    ['evening', 'End of the day', 'Stops you when your work hours end'], ['other', 'Something else', 'A break to set up yourself']];

function el(tag, className, attrs = {}, ...children) {
    const node = document.createElement(tag);
    if (className) node.className = className;
    for (const [k, v] of Object.entries(attrs)) if (v !== null && v !== undefined && v !== false) node.setAttribute(k, v === true ? '' : v);
    node.append(...children);
    return node;
}

const clock = m => `${String(Math.floor(m / 60) % 24).padStart(2, '0')}:${String(m % 60).padStart(2, '0')}`;
const minutes = text => { const [h, m] = text.split(':').map(Number); return 60 * h + m; };
const span = m => m < 60 ? `${m} min` : m % 60 ? `${Math.floor(m / 60)} h ${m % 60} min` : `${m / 60} h`;

const button = (label, kind, title, click, attrs = {}) => {
    const b = el('button', `bw-btn bw-btn-sm bw-btn-${kind}`, {type: 'button', title, ...attrs}, label);
    b.addEventListener('click', click);
    return b;
};

// Buttons of which one is on; `pick` hears which.
function choice(options, value, pick, className = '') {
    const root = el('div', `bt-plan-choice ${className}`, {role: 'group'});
    for (const [v, label] of options) {
        const b = el('button', '', {type: 'button', 'data-value': v, 'aria-pressed': String(v === value)}, label);
        b.addEventListener('click', () => pick(v));
        root.append(b);
    }
    return root;
}

export class Planner {
    constructor(root, data, refused, act) {
        this.root = root;
        this.act = act;
        this.data = data.value;
        this.date = this.data.days[0].date;
        this.once = false;            // changes are for this day only
        this.rules = new Map();       // rule id -> its card
        this.top = el('div', 'bt-plan-next');
        this.days = el('div');
        this.hours = el('div', 'bt-plan-row');
        this.line = el('div', 'bt-plan-line');
        this.list = el('div', 'bt-plan-rules');
        this.add = el('div', 'bt-plan-row');
        this.more = el('div', 'bt-plan-row');
        this.refused = el('div', 'bt-plan-refused', {role: 'alert'});
        for (const [preset, label, title] of PRESETS)
            this.add.append(button(`+ ${label}`, 'secondary', title, () => this.send('add', 0, preset), {'data-preset': preset}));
        root.append(this.top, this.days, this.hours, this.line, this.refused, el('h3', 'bt-plan-heading', {}, 'Breaks'), this.list, this.add, this.more);
        data.on(value => { this.data = value; if (!this.dragging) this.render(); });
        refused.on(text => { this.refused.textContent = text; });
        this.refused.textContent = refused.value;
        this.render();
    }

    send(action, id = 0, value = null) { this.act.notify([action, id, value]); }
    get day() { return this.data.days.find(d => d.date === this.date) || this.data.days[0]; }
    // The day a change is for: only this one, or "" for every week.
    get only() { return this.once ? this.day.date : ''; }

    render() {
        this.date = this.day.date;
        this.drawNext();
        this.drawDays();
        this.drawHours();
        this.drawLine();
        this.drawRules();
        this.drawMore();
    }

    drawNext() {
        const {next, quiet, taken, skipped} = this.data;
        const mood = skipped > taken ? '😿' : taken ? '😺' : '🐈';
        const title = quiet ? `No breaks until ${quiet}` : !next ? 'No more breaks today' :
            next.minutes < 1 ? `${next.title} is about to start` : `${next.title} in ${span(next.minutes)}`;
        const sub = [quiet || !next ? '' : `around ${clock(next.from)}`,
                     taken + skipped ? `last 7 days: ${taken} taken, ${skipped} skipped` : ''].filter(Boolean).join(' · ');
        const now = el('div', 'bt-plan-choice', {role: 'group', 'aria-label': 'Take a break now'},
            ...[5, 10, 20].map(m => { const b = el('button', '', {type: 'button', 'data-rest': m, title: `Take a break of ${m} minutes now`}, `${m} min`);
                b.addEventListener('click', () => this.send('rest', 0, m)); return b; }));
        this.top.replaceChildren(el('span', 'bt-plan-cat', {'aria-hidden': 'true'}, mood),
            el('div', 'bt-plan-next-text', {}, el('div', 'bt-plan-next-title', {}, title), el('div', 'bt-plan-muted', {}, sub)),
            el('span', 'bt-plan-muted', {}, 'Break now'), now,
            ...(quiet ? [button('Breaks again', 'secondary', 'Breaks come as planned again', () => this.send('quiet', 0, 0))] :
                [button('None for 1 h', 'secondary', 'No breaks for an hour, for a meeting', () => this.send('quiet', 0, 60)),
                 button('None today', 'secondary', 'No more breaks today', () => this.send('quiet', 0, -1))]));
    }

    drawDays() {
        const root = el('div', 'bt-plan-choice bt-plan-days', {role: 'group', 'aria-label': 'Day'});
        for (const d of this.data.days) {
            const b = el('button', d.changed ? 'bt-plan-changed' : '', {type: 'button', 'data-date': d.date, 'aria-pressed': String(d.date === this.date),
                title: d.changed ? `${d.long}, different from the usual week` : d.long}, d.short, el('span', 'bt-plan-daynumber', {}, String(d.number)));
            b.addEventListener('click', () => { this.date = d.date; this.once = false; this.render(); });
            root.append(b);
        }
        this.days.replaceChildren(root);
    }

    setHours(from, to, days = [this.day.weekday]) { this.send('hours', 0, {from, to, days, day: this.only}); }

    drawHours() {
        // Not while one of its inputs is being used.
        if (this.hours.contains(document.activeElement) && document.activeElement.matches('input[type=time]')) return;
        const d = this.day, h = d.hours;
        const works = el('input', '', {type: 'checkbox', 'data-field': 'works'});
        works.checked = !!h;
        works.addEventListener('change', () => works.checked ? this.setHours(540, 1080) : this.setHours(null, null));
        const time = (field, value) => {
            const input = el('input', 'bt-plan-input', {type: 'time', 'data-field': field, 'aria-label': field === 'from' ? 'Work starts' : 'Work ends'});
            input.value = clock(value);
            input.addEventListener('change', () => {
                if (!input.value) return;
                const v = minutes(input.value);
                input.blur();
                field === 'from' ? this.setHours(v, h.to) : this.setHours(h.from, v || 1440);
            });
            return input;
        };
        this.hours.replaceChildren(
            choice([['', `Every ${d.name}`], ['once', `Only ${d.long}`]], this.once ? 'once' : '', v => { this.once = v === 'once'; this.render(); }, 'bt-plan-scope'),
            el('label', 'bt-plan-toggle', {}, works, h ? 'Work from' : 'Work'),
            ...(h ? [time('from', h.from), el('span', 'bt-plan-muted', {}, 'to'), time('to', h.to)] : []),
            ...(h && !this.once && d.weekday <= 5 ? [button('Same Mon to Fri', 'ghost', 'Use these hours from Monday to Friday', () => this.setHours(h.from, h.to, [1, 2, 3, 4, 5]))] : []),
            el('span', 'bt-plan-spacer'),
            ...(d.changed ? [button('Back to the usual week', 'ghost', `Drop what is different on ${d.long}`, () => this.send('reset_day', 0, d.date))] : []));
    }

    // ── the timeline ────────────────────────────────────────────────────────

    // The part of the day it shows: the work hours and every break, with an hour around them.
    range() {
        const d = this.day, all = [...d.blocks, ...d.past];
        const from = Math.min(d.hours ? d.hours.from : 540, ...all.map(b => b.from), d.today ? this.data.now : 1440);
        const to = Math.max(d.hours ? d.hours.to : 1080, ...all.map(b => Math.min(b.to, b.from + 180)), d.today ? this.data.now : 0);
        return [Math.max(0, Math.floor(from / 60) * 60 - 60), Math.min(1440, Math.ceil(to / 60) * 60 + 60)];
    }

    drawLine() {
        const d = this.day, [start, end] = this.span = this.range();
        const x = m => `${100 * (Math.min(Math.max(m, start), end) - start) / (end - start)}%`;
        const place = (node, from, to) => { node.style.left = x(from); if (to !== undefined) node.style.width = `calc(${x(to)} - ${x(from)})`; return node; };
        this.place = place;
        const track = el('div', 'bt-plan-track');
        const nodes = [track];
        if (d.hours) {
            track.append(this.work = place(el('div', 'bt-plan-work'), d.hours.from, d.hours.to));
            for (const side of ['from', 'to']) {
                const edge = place(el('div', 'bt-plan-edge', {'data-edge': side, title: `Work ${side === 'from' ? 'starts' : 'ends'} at ${clock(d.hours[side])}, drag to change`}), d.hours[side]);
                this.drag(edge, () => ({...d.hours}), (h, by) => {
                    h[side] = side === 'from' ? Math.min(Math.max(0, h.from + by), h.to - 30) : Math.max(Math.min(1440, h.to + by), h.from + 30);
                    place(edge, h[side]);
                    place(this.work, h.from, h.to);
                }, h => this.setHours(h.from, h.to));
                nodes.push(edge);
            }
        }
        const step = end - start > 900 ? 180 : end - start > 600 ? 120 : 60;
        for (let m = Math.ceil(start / step) * step; m <= end; m += step) nodes.push(place(el('span', 'bt-plan-tick', {}, clock(m)), m));
        for (const p of d.past) nodes.push(place(el('div', `bt-plan-block bt-plan-${p.outcome}`, {title: `${p.title}: ${p.outcome}, ${clock(p.from)} to ${clock(p.to)}`}), p.from, Math.max(p.to, p.from + 1)));
        for (const b of d.blocks) nodes.push(this.block(b));
        if (d.today) nodes.push(place(el('div', 'bt-plan-now', {title: `Now, ${clock(this.data.now)}`}), this.data.now));
        this.line.replaceChildren(...nodes);
    }

    block(b) {
        const label = () => [el('b', '', {}, b.title), clock(b.from)];
        const node = el('div', `bt-plan-block ${b.fixed ? 'bt-plan-fixed' : 'bt-plan-regular'}`, {'data-rule': b.rule,
            title: `${b.title}, ${b.fixed ? '' : 'about '}${clock(b.from)} to ${clock(b.to)}` + (b.fixed ? ', drag to move it' : ' when you work without a pause')});
        if (b.fixed) node.append(...label());
        this.place(node, b.from, b.to);
        if (!b.fixed) return node;
        const show = c => { this.place(node, c.from, c.to); node.replaceChildren(el('b', '', {}, b.title), `${clock(c.from)} · ${span(c.to - c.from)}`); };
        const done = c => this.send('move', b.rule, {time: c.from, minutes: c.to - c.from, day: this.only});
        // The rule's own length: a block that ends at midnight may go on after it.
        const length = this.data.rules.find(r => r.id === b.rule)?.minutes || b.to - b.from;
        const grip = el('div', 'bt-plan-grip', {title: 'Drag to change how long it takes'});
        node.append(grip);
        this.drag(grip, () => ({from: b.from, to: b.to}), (c, by) => { c.to = Math.max(c.from + 5, Math.min(1440, c.to + by)); show(c); }, done, node);
        this.drag(node, () => ({from: b.from, to: b.from + length}), (c, by) => {
            const from = Math.max(0, Math.min(1435, c.from + by));
            c.to += from - c.from;
            c.from = from;
            show(c);
        }, done, node);
        return node;
    }

    // Drag `handle` along the line, in steps of 5 minutes: `begin()` gives what
    // is dragged, `move(it, by)` changes it, `done(it)` sends it.
    drag(handle, begin, move, done, moving = handle) {
        handle.addEventListener('pointerdown', e => {
            if (e.button !== 0) return;
            e.preventDefault();
            e.stopPropagation();
            const perPixel = (this.span[1] - this.span[0]) / this.line.clientWidth;
            let x = e.clientX, moved = false;
            const it = begin();
            this.dragging = true;
            handle.setPointerCapture(e.pointerId);
            const go = ev => {
                const by = Math.round((ev.clientX - x) * perPixel / 5) * 5;
                if (!by) return;
                x += by / perPixel;
                moved = true;
                moving.classList.add('bt-plan-dragging');
                move(it, by);
            };
            const stop = ev => {
                handle.removeEventListener('pointermove', go);
                handle.removeEventListener('pointerup', stop);
                handle.removeEventListener('pointercancel', stop);
                this.dragging = false;
                if (moved && ev.type === 'pointerup') done(it);
                else this.render();
            };
            handle.addEventListener('pointermove', go);
            handle.addEventListener('pointerup', stop);
            handle.addEventListener('pointercancel', stop);
        });
    }

    // ── the breaks ──────────────────────────────────────────────────────────

    drawRules() {
        const ids = new Set(this.data.rules.map(r => r.id));
        for (const [id, card] of this.rules) if (!ids.has(id)) { card.node.remove(); this.rules.delete(id); }
        for (const r of this.data.rules) {
            let card = this.rules.get(r.id);
            if (card && card.kind !== r.kind) { card.node.remove(); card = null; }
            if (!card) {
                card = this.ruleCard(r);
                this.rules.set(r.id, card);
                this.list.append(card.node);
            }
            card.show(r);
        }
        this.empty ??= el('div', 'bt-plan-muted', {}, 'None yet. Add one, or tell the chat how you want your day to look.');
        if (this.data.rules.length) this.empty.remove(); else this.list.append(this.empty);
    }

    // One break's card. It is built once; `show` fills in what changed, but not
    // the input someone is typing in.
    ruleCard(r) {
        const fills = [];
        const field = (name, attrs, read, value) => {
            const input = el('input', `bt-plan-input ${attrs.class || ''}`, {...attrs, class: null, 'data-field': name});
            input.addEventListener('change', () => { const v = read(input); if (v !== null) this.send('set', r.id, [name, v]); });
            fills.push(x => { if (input !== document.activeElement || input.type === 'number') input.value = value(x); });
            return input;
        };
        const number = (name, label, min) => field(name, {type: 'number', min, max: 1440, 'aria-label': label},
            i => i.value === '' ? null : Math.round(Number(i.value)), x => x[name]);
        const words = text => el('span', 'bt-plan-muted', {}, text);

        const enabled = el('input', '', {type: 'checkbox', title: 'On or off', 'data-field': 'enabled'});
        enabled.addEventListener('change', () => this.send('set', r.id, ['enabled', enabled.checked]));
        const title = field('title', {type: 'text', class: 'bt-plan-title', 'aria-label': 'Title'}, i => i.value.trim() || null, x => x.title);
        const limits = el('span', 'bt-plan-limits');
        const days = el('span', 'bt-plan-weekdays', {role: 'group', 'aria-label': 'Weekdays'}, ...WEEKDAYS.map((label, i) => {
            const b = el('button', '', {type: 'button', 'data-day': i + 1}, label);
            b.addEventListener('click', () => {
                const now = card.days.includes(i + 1) ? card.days.filter(d => d !== i + 1) : [...card.days, i + 1].sort();
                if (now.length) this.send('set', r.id, ['days', now]);
            });
            return b;
        }));
        const long = el('span', 'bt-plan-row');
        const when = r.kind === 'at' ?
            [words('At'), field('time', {type: 'time', 'aria-label': 'Starts at'}, i => i.value || null, x => clock(x.time)),
             words('for'), number('minutes', 'Minutes', 1), words('min')] :
            [words('After'), number('work', 'Minutes of work', 5), words('min of work,'), number('minutes', 'Minutes', 1), words('min'), long];
        if (r.kind === 'every') {
            const on = el('input', '', {type: 'checkbox', 'data-field': 'longer'});
            on.addEventListener('change', () => this.send('set', r.id, ['long_nth', on.checked ? 4 : 0]));
            const some = el('span', 'bt-plan-row', {}, number('long_nth', 'Which one is longer', 2), words('breaks,'), number('long_minutes', 'Minutes of the longer one', 1), words('min'));
            long.append(el('label', 'bt-plan-toggle', {}, on, words('a longer one every')), some);
            fills.push(x => { on.checked = x.long_nth > 0; some.style.display = x.long_nth > 0 ? '' : 'none'; });
        }
        const message = field('message', {type: 'text', class: 'bt-plan-message', placeholder: 'What to do in the break (optional)', 'aria-label': 'Message'}, i => i.value, x => x.message);
        // While a single day is planned: off that day, not out of the plan.
        const remove = button('Remove', 'ghost', '', () => this.once ? this.send('leave_out', r.id, this.day.date) : this.send('remove', r.id));
        const node = el('div', 'bt-plan-rule', {'data-rule': r.id},
            el('div', 'bt-plan-row', {}, enabled, title, limits, remove),
            el('div', 'bt-plan-row', {}, ...when, el('span', 'bt-plan-spacer'), days),
            el('div', 'bt-plan-row', {}, message));
        const card = {node, kind: r.kind, days: [], show: x => {
            card.days = x.days.length ? x.days : [1, 2, 3, 4, 5, 6, 7];
            enabled.checked = x.enabled;
            node.classList.toggle('bt-plan-rule-off', !x.enabled);
            remove.textContent = this.once ? `Not on ${this.day.long}` : 'Remove';
            remove.title = this.once ? 'Leave it out on this day only' : 'Remove it from the plan';
            limits.textContent = x.limits;
            limits.style.display = x.limits ? '' : 'none';
            for (const b of days.children) b.setAttribute('aria-pressed', String(card.days.includes(Number(b.dataset.day))));
            for (const fill of fills) fill(x);
        }};
        return card;
    }

    drawMore() {
        const {always, saver} = this.data;
        const box = el('input', '', {type: 'checkbox', 'data-field': 'always'});
        box.checked = always;
        box.addEventListener('change', () => this.send('always', 0, box.checked));
        this.more.replaceChildren(
            el('label', 'bt-plan-toggle', {title: 'Breaks after so much work also come when you work outside your work hours'}, box, 'Regular breaks also outside work hours'),
            el('span', 'bt-plan-spacer'),
            el('span', 'bt-plan-muted', {title: 'Drawn over the break screen once the mouse rests'}, 'Screensaver'),
            choice(SAVERS, saver, v => this.send('saver', 0, v), 'bt-plan-saver'),
            ...(saver ? [button('Try it', 'ghost', 'Full screen, until you click or press a key', () => preview(saver))] : []));
    }
}

// A look at a screensaver, in full screen where the browser allows it.
function preview(name) {
    const canvas = el('canvas'), root = el('div', 'bt-plan-preview', {}, canvas);
    document.body.append(root);
    const stop = run(name, canvas);
    const end = () => {
        window.removeEventListener('keydown', end, true);
        document.removeEventListener('fullscreenchange', left);
        stop();
        if (document.fullscreenElement === root) document.exitFullscreen();
        root.remove();
    };
    const left = () => { if (document.fullscreenElement !== root) end(); };
    root.addEventListener('click', end);
    window.addEventListener('keydown', end, true);
    root.requestFullscreen().then(() => document.addEventListener('fullscreenchange', left),
                                  e => console.warn('no full screen for the preview:', e.message));
}
