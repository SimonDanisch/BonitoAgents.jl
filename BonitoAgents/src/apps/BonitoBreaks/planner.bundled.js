// deno-fmt-ignore-file
// deno-lint-ignore-file
// This code was bundled using `deno bundle` and it's not recommended to edit it manually

function aurora(canvas) {
    const gl = canvas.getContext('webgl');
    if (!gl) return stars(canvas);
    const compile = (type, source)=>{
        const shader = gl.createShader(type);
        gl.shaderSource(shader, source);
        gl.compileShader(shader);
        if (!gl.getShaderParameter(shader, gl.COMPILE_STATUS)) throw new Error(gl.getShaderInfoLog(shader));
        return shader;
    };
    const program = gl.createProgram();
    gl.attachShader(program, compile(gl.VERTEX_SHADER, 'attribute vec2 p; void main() { gl_Position = vec4(p, 0.0, 1.0); }'));
    gl.attachShader(program, compile(gl.FRAGMENT_SHADER, `
        precision highp float;
        uniform vec2 size;
        uniform float time;
        float hash(vec2 p) { p = fract(p * vec2(123.34, 456.21)); p += dot(p, p + 45.32); return fract(p.x * p.y); }
        float noise(vec2 p) {
            vec2 i = floor(p), f = fract(p);
            f = f * f * (3.0 - 2.0 * f);
            return mix(mix(hash(i), hash(i + vec2(1, 0)), f.x), mix(hash(i + vec2(0, 1)), hash(i + vec2(1, 1)), f.x), f.y);
        }
        float layers(vec2 p) {
            float v = 0.0, a = 0.5;
            for (int i = 0; i < 4; i++) { v += a * noise(p); p = p * 2.03 + 7.1; a *= 0.5; }
            return v;
        }
        void main() {
            vec2 uv = gl_FragCoord.xy / size;
            vec2 p = vec2(uv.x * size.x / size.y, uv.y);
            vec3 color = mix(vec3(0.02, 0.05, 0.10), vec3(0.01, 0.01, 0.05), uv.y);
            // Another hash: the one above repeats on whole numbers, and the stars would form a grid.
            float star = fract(sin(dot(floor(gl_FragCoord.xy / 1.5), vec2(12.9898, 78.233))) * 43758.5453);
            color += step(0.9985, star) * (0.35 + 0.35 * sin(time * 1.5 + star * 9000.0)) * smoothstep(0.2, 0.6, uv.y);
            for (int i = 0; i < 3; i++) {
                float k = float(i);
                float edge = 0.30 + 0.13 * k + 0.22 * (layers(vec2(p.x * 1.3 + k * 4.0, time * 0.045 + k)) - 0.5);
                float above = uv.y - edge;
                float rays = 0.45 + 0.75 * layers(vec2(p.x * 9.0 + time * 0.10 + k * 11.0, time * 0.16));
                float light = smoothstep(0.0, 0.03, above) * exp(-above * (5.0 + k)) * rays;
                vec3 tint = mix(vec3(0.10, 0.95, 0.55), vec3(0.55, 0.25, 0.95), clamp(above * 3.2 + 0.18 * k, 0.0, 1.0));
                color += tint * light * (0.75 - 0.16 * k);
            }
            float hills = 0.07 + 0.09 * layers(vec2(p.x * 2.2, 3.0));
            color *= smoothstep(hills - 0.003, hills + 0.003, uv.y);
            gl_FragColor = vec4(color, 1.0);
        }`));
    gl.linkProgram(program);
    if (!gl.getProgramParameter(program, gl.LINK_STATUS)) throw new Error(gl.getProgramInfoLog(program));
    gl.useProgram(program);
    gl.bindBuffer(gl.ARRAY_BUFFER, gl.createBuffer());
    gl.bufferData(gl.ARRAY_BUFFER, new Float32Array([
        -1,
        -1,
        3,
        -1,
        -1,
        3
    ]), gl.STATIC_DRAW);
    const position = gl.getAttribLocation(program, 'p');
    gl.enableVertexAttribArray(position);
    gl.vertexAttribPointer(position, 2, gl.FLOAT, false, 0, 0);
    const size = gl.getUniformLocation(program, 'size'), time = gl.getUniformLocation(program, 'time');
    return (seconds)=>{
        fit(canvas, 0.5);
        gl.viewport(0, 0, canvas.width, canvas.height);
        gl.uniform2f(size, canvas.width, canvas.height);
        gl.uniform1f(time, seconds);
        gl.drawArrays(gl.TRIANGLES, 0, 3);
    };
}
function stars(canvas) {
    const c = canvas.getContext('2d');
    const born = (far)=>({
            x: Math.random() * 2 - 1,
            y: Math.random() * 2 - 1,
            z: far ? 1 : Math.random(),
            hue: 200 + 60 * Math.random()
        });
    const field = Array.from({
        length: 420
    }, ()=>born(false));
    let before = 0;
    return (seconds)=>{
        fit(canvas, 1);
        const dt = Math.min(0.1, seconds - before), w = canvas.width, h = canvas.height, r = Math.max(w, h) / 2;
        before = seconds;
        c.fillStyle = '#05070f';
        c.fillRect(0, 0, w, h);
        c.lineCap = 'round';
        for (const s of field){
            const z = s.z;
            s.z -= 0.06 * dt;
            const x = w / 2 + s.x / s.z * r * 0.5, y = h / 2 + s.y / s.z * r * 0.5;
            if (s.z <= 0.02 || x < 0 || x > w || y < 0 || y > h) {
                Object.assign(s, born(true));
                continue;
            }
            const near = 1 - s.z;
            c.strokeStyle = `hsla(${s.hue}, 80%, ${70 + 25 * near}%, ${0.15 + 0.85 * near})`;
            c.lineWidth = 0.6 + 2.6 * near;
            c.beginPath();
            c.moveTo(w / 2 + s.x / z * r * 0.5, h / 2 + s.y / z * r * 0.5);
            c.lineTo(x, y);
            c.stroke();
        }
    };
}
function cat(canvas) {
    const c = canvas.getContext('2d');
    const faces = [
        '🐈',
        '🐱',
        '😺',
        '😸',
        '😻',
        '🐈‍⬛'
    ];
    let face = 0, x = 0.31, y = 0.42, dx = 1, dy = 1, before = 0, confetti = [];
    return (seconds)=>{
        fit(canvas, 1);
        const dt = Math.min(0.1, seconds - before), w = canvas.width, h = canvas.height, size = Math.min(w, h) * 0.18;
        before = seconds;
        const speed = Math.min(w, h) * 0.13;
        let px = x * (w - size) + dx * speed * dt, py = y * (h - size) + dy * speed * dt;
        const hitX = px <= 0 || px >= w - size, hitY = py <= 0 || py >= h - size;
        if (hitX) {
            dx = px <= 0 ? 1 : -1;
            px = Math.max(0, Math.min(w - size, px));
        }
        if (hitY) {
            dy = py <= 0 ? 1 : -1;
            py = Math.max(0, Math.min(h - size, py));
        }
        if (hitX || hitY) face = (face + 1) % faces.length;
        if (hitX && Math.min(py, h - size - py) < size * 0.12 || hitY && Math.min(px, w - size - px) < size * 0.12) {
            for(let i = 0; i < 90; i++)confetti.push({
                x: px + size / 2,
                y: py + size / 2,
                vx: (Math.random() - 0.5) * w * 0.5,
                vy: -Math.random() * h * 0.6,
                hue: 360 * Math.random(),
                life: 2.5
            });
        }
        x = w > size ? px / (w - size) : 0;
        y = h > size ? py / (h - size) : 0;
        c.fillStyle = '#0b1020';
        c.fillRect(0, 0, w, h);
        for (const p of confetti){
            p.life -= dt;
            p.vy += h * 0.6 * dt;
            p.x += p.vx * dt;
            p.y += p.vy * dt;
            c.fillStyle = `hsla(${p.hue}, 90%, 65%, ${Math.max(0, Math.min(1, p.life))})`;
            c.fillRect(p.x, p.y, size * 0.05, size * 0.08);
        }
        confetti = confetti.filter((p)=>p.life > 0);
        c.font = `${size * 0.82}px serif`;
        c.textAlign = 'center';
        c.textBaseline = 'middle';
        c.fillStyle = '#fff';
        c.fillText(faces[face], px + size / 2, py + size / 2);
    };
}
function fit(canvas, scale) {
    const k = scale * Math.min(window.devicePixelRatio || 1, 1.5);
    const w = Math.max(1, Math.round(canvas.clientWidth * k)), h = Math.max(1, Math.round(canvas.clientHeight * k));
    if (canvas.width !== w || canvas.height !== h) {
        canvas.width = w;
        canvas.height = h;
    }
}
const SAVERS = {
    aurora,
    stars,
    cat
};
function run(name, canvas) {
    const frame = SAVERS[name](canvas), start = performance.now();
    let id = requestAnimationFrame(function next(now) {
        frame((now - start) / 1000);
        id = requestAnimationFrame(next);
    });
    return ()=>cancelAnimationFrame(id);
}
const WEEKDAYS = [
    'Mo',
    'Tu',
    'We',
    'Th',
    'Fr',
    'Sa',
    'Su'
];
const SAVERS1 = [
    [
        '',
        'Off'
    ],
    [
        'aurora',
        'Northern lights'
    ],
    [
        'stars',
        'Stars'
    ],
    [
        'cat',
        'Cat'
    ]
];
const PRESETS = [
    [
        'lunch',
        'Lunch',
        '12:30 for 45 min'
    ],
    [
        'regular',
        'Every 50 min',
        '10 min after 50 min of work'
    ],
    [
        'pomodoro',
        'Pomodoro',
        '5 min after 25 min of work, every 4th one 20 min'
    ],
    [
        'evening',
        'End of the day',
        'Stops you when your work hours end'
    ],
    [
        'other',
        'Something else',
        'A break to set up yourself'
    ]
];
function el(tag, className, attrs = {}, ...children) {
    const node = document.createElement(tag);
    if (className) node.className = className;
    for (const [k, v] of Object.entries(attrs))if (v !== null && v !== undefined && v !== false) node.setAttribute(k, v === true ? '' : v);
    node.append(...children);
    return node;
}
const clock = (m)=>`${String(Math.floor(m / 60) % 24).padStart(2, '0')}:${String(m % 60).padStart(2, '0')}`;
const minutes = (text)=>{
    const [h, m] = text.split(':').map(Number);
    return 60 * h + m;
};
const span = (m)=>m < 60 ? `${m} min` : m % 60 ? `${Math.floor(m / 60)} h ${m % 60} min` : `${m / 60} h`;
const button = (label, kind, title, click, attrs = {})=>{
    const b = el('button', `bw-btn bw-btn-sm bw-btn-${kind}`, {
        type: 'button',
        title,
        ...attrs
    }, label);
    b.addEventListener('click', click);
    return b;
};
function choice(options, value, pick, className = '') {
    const root = el('div', `bt-plan-choice ${className}`, {
        role: 'group'
    });
    for (const [v, label] of options){
        const b = el('button', '', {
            type: 'button',
            'data-value': v,
            'aria-pressed': String(v === value)
        }, label);
        b.addEventListener('click', ()=>pick(v));
        root.append(b);
    }
    return root;
}
class Planner {
    constructor(root, data, refused, act){
        this.root = root;
        this.act = act;
        this.data = data.value;
        this.date = this.data.days[0].date;
        this.once = false;
        this.rules = new Map();
        this.top = el('div', 'bt-plan-next');
        this.days = el('div');
        this.hours = el('div', 'bt-plan-row');
        this.line = el('div', 'bt-plan-line');
        this.list = el('div', 'bt-plan-rules');
        this.add = el('div', 'bt-plan-row');
        this.more = el('div', 'bt-plan-row');
        this.refused = el('div', 'bt-plan-refused', {
            role: 'alert'
        });
        for (const [preset, label, title] of PRESETS)this.add.append(button(`+ ${label}`, 'secondary', title, ()=>this.send('add', 0, preset), {
            'data-preset': preset
        }));
        root.append(this.top, this.days, this.hours, this.line, this.refused, el('h3', 'bt-plan-heading', {}, 'Breaks'), this.list, this.add, this.more);
        data.on((value)=>{
            this.data = value;
            if (!this.dragging) this.render();
        });
        refused.on((text)=>{
            this.refused.textContent = text;
        });
        this.refused.textContent = refused.value;
        this.render();
    }
    send(action, id = 0, value = null) {
        this.act.notify([
            action,
            id,
            value
        ]);
    }
    get day() {
        return this.data.days.find((d)=>d.date === this.date) || this.data.days[0];
    }
    get only() {
        return this.once ? this.day.date : '';
    }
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
        const { next , quiet , taken , skipped  } = this.data;
        const mood = skipped > taken ? '😿' : taken ? '😺' : '🐈';
        const title = quiet ? `No breaks until ${quiet}` : !next ? 'No more breaks today' : next.minutes < 1 ? `${next.title} is about to start` : `${next.title} in ${span(next.minutes)}`;
        const sub = [
            quiet || !next ? '' : `around ${clock(next.from)}`,
            taken + skipped ? `last 7 days: ${taken} taken, ${skipped} skipped` : ''
        ].filter(Boolean).join(' · ');
        const now = el('div', 'bt-plan-choice', {
            role: 'group',
            'aria-label': 'Take a break now'
        }, ...[
            5,
            10,
            20
        ].map((m)=>{
            const b = el('button', '', {
                type: 'button',
                'data-rest': m,
                title: `Take a break of ${m} minutes now`
            }, `${m} min`);
            b.addEventListener('click', ()=>this.send('rest', 0, m));
            return b;
        }));
        this.top.replaceChildren(el('span', 'bt-plan-cat', {
            'aria-hidden': 'true'
        }, mood), el('div', 'bt-plan-next-text', {}, el('div', 'bt-plan-next-title', {}, title), el('div', 'bt-plan-muted', {}, sub)), el('span', 'bt-plan-muted', {}, 'Break now'), now, ...quiet ? [
            button('Breaks again', 'secondary', 'Breaks come as planned again', ()=>this.send('quiet', 0, 0))
        ] : [
            button('None for 1 h', 'secondary', 'No breaks for an hour, for a meeting', ()=>this.send('quiet', 0, 60)),
            button('None today', 'secondary', 'No more breaks today', ()=>this.send('quiet', 0, -1))
        ]);
    }
    drawDays() {
        const root = el('div', 'bt-plan-choice bt-plan-days', {
            role: 'group',
            'aria-label': 'Day'
        });
        for (const d of this.data.days){
            const b = el('button', d.changed ? 'bt-plan-changed' : '', {
                type: 'button',
                'data-date': d.date,
                'aria-pressed': String(d.date === this.date),
                title: d.changed ? `${d.long}, different from the usual week` : d.long
            }, d.short, el('span', 'bt-plan-daynumber', {}, String(d.number)));
            b.addEventListener('click', ()=>{
                this.date = d.date;
                this.once = false;
                this.render();
            });
            root.append(b);
        }
        this.days.replaceChildren(root);
    }
    setHours(from, to, days = [
        this.day.weekday
    ]) {
        this.send('hours', 0, {
            from,
            to,
            days,
            day: this.only
        });
    }
    drawHours() {
        if (this.hours.contains(document.activeElement) && document.activeElement.matches('input[type=time]')) return;
        const d = this.day, h = d.hours;
        const works = el('input', '', {
            type: 'checkbox',
            'data-field': 'works'
        });
        works.checked = !!h;
        works.addEventListener('change', ()=>works.checked ? this.setHours(540, 1080) : this.setHours(null, null));
        const time = (field, value)=>{
            const input = el('input', 'bt-plan-input', {
                type: 'time',
                'data-field': field,
                'aria-label': field === 'from' ? 'Work starts' : 'Work ends'
            });
            input.value = clock(value);
            input.addEventListener('change', ()=>{
                if (!input.value) return;
                const v = minutes(input.value);
                input.blur();
                field === 'from' ? this.setHours(v, h.to) : this.setHours(h.from, v || 1440);
            });
            return input;
        };
        this.hours.replaceChildren(choice([
            [
                '',
                `Every ${d.name}`
            ],
            [
                'once',
                `Only ${d.long}`
            ]
        ], this.once ? 'once' : '', (v)=>{
            this.once = v === 'once';
            this.render();
        }, 'bt-plan-scope'), el('label', 'bt-plan-toggle', {}, works, h ? 'Work from' : 'Work'), ...h ? [
            time('from', h.from),
            el('span', 'bt-plan-muted', {}, 'to'),
            time('to', h.to)
        ] : [], ...h && !this.once && d.weekday <= 5 ? [
            button('Same Mon to Fri', 'ghost', 'Use these hours from Monday to Friday', ()=>this.setHours(h.from, h.to, [
                    1,
                    2,
                    3,
                    4,
                    5
                ]))
        ] : [], el('span', 'bt-plan-spacer'), ...d.changed ? [
            button('Back to the usual week', 'ghost', `Drop what is different on ${d.long}`, ()=>this.send('reset_day', 0, d.date))
        ] : []);
    }
    range() {
        const d = this.day, all = [
            ...d.blocks,
            ...d.past
        ];
        const from = Math.min(d.hours ? d.hours.from : 540, ...all.map((b)=>b.from), d.today ? this.data.now : 1440);
        const to = Math.max(d.hours ? d.hours.to : 1080, ...all.map((b)=>Math.min(b.to, b.from + 180)), d.today ? this.data.now : 0);
        return [
            Math.max(0, Math.floor(from / 60) * 60 - 60),
            Math.min(1440, Math.ceil(to / 60) * 60 + 60)
        ];
    }
    drawLine() {
        const d = this.day, [start, end] = this.span = this.range();
        const x = (m)=>`${100 * (Math.min(Math.max(m, start), end) - start) / (end - start)}%`;
        const place = (node, from, to)=>{
            node.style.left = x(from);
            if (to !== undefined) node.style.width = `calc(${x(to)} - ${x(from)})`;
            return node;
        };
        this.place = place;
        const track = el('div', 'bt-plan-track');
        const nodes = [
            track
        ];
        if (d.hours) {
            track.append(this.work = place(el('div', 'bt-plan-work'), d.hours.from, d.hours.to));
            for (const side of [
                'from',
                'to'
            ]){
                const edge = place(el('div', 'bt-plan-edge', {
                    'data-edge': side,
                    title: `Work ${side === 'from' ? 'starts' : 'ends'} at ${clock(d.hours[side])}, drag to change`
                }), d.hours[side]);
                this.drag(edge, ()=>({
                        ...d.hours
                    }), (h, by)=>{
                    h[side] = side === 'from' ? Math.min(Math.max(0, h.from + by), h.to - 30) : Math.max(Math.min(1440, h.to + by), h.from + 30);
                    place(edge, h[side]);
                    place(this.work, h.from, h.to);
                }, (h)=>this.setHours(h.from, h.to));
                nodes.push(edge);
            }
        }
        const step = end - start > 900 ? 180 : end - start > 600 ? 120 : 60;
        for(let m = Math.ceil(start / step) * step; m <= end; m += step)nodes.push(place(el('span', 'bt-plan-tick', {}, clock(m)), m));
        for (const p of d.past)nodes.push(place(el('div', `bt-plan-block bt-plan-${p.outcome}`, {
            title: `${p.title}: ${p.outcome}, ${clock(p.from)} to ${clock(p.to)}`
        }), p.from, Math.max(p.to, p.from + 1)));
        for (const b of d.blocks)nodes.push(this.block(b));
        if (d.today) nodes.push(place(el('div', 'bt-plan-now', {
            title: `Now, ${clock(this.data.now)}`
        }), this.data.now));
        this.line.replaceChildren(...nodes);
    }
    block(b) {
        const label = ()=>[
                el('b', '', {}, b.title),
                clock(b.from)
            ];
        const node = el('div', `bt-plan-block ${b.fixed ? 'bt-plan-fixed' : 'bt-plan-regular'}`, {
            'data-rule': b.rule,
            title: `${b.title}, ${b.fixed ? '' : 'about '}${clock(b.from)} to ${clock(b.to)}` + (b.fixed ? ', drag to move it' : ' when you work without a pause')
        });
        if (b.fixed) node.append(...label());
        this.place(node, b.from, b.to);
        if (!b.fixed) return node;
        const show = (c)=>{
            this.place(node, c.from, c.to);
            node.replaceChildren(el('b', '', {}, b.title), `${clock(c.from)} · ${span(c.to - c.from)}`);
        };
        const done = (c)=>this.send('move', b.rule, {
                time: c.from,
                minutes: c.to - c.from,
                day: this.only
            });
        const length = this.data.rules.find((r)=>r.id === b.rule)?.minutes || b.to - b.from;
        const grip = el('div', 'bt-plan-grip', {
            title: 'Drag to change how long it takes'
        });
        node.append(grip);
        this.drag(grip, ()=>({
                from: b.from,
                to: b.to
            }), (c, by)=>{
            c.to = Math.max(c.from + 5, Math.min(1440, c.to + by));
            show(c);
        }, done, node);
        this.drag(node, ()=>({
                from: b.from,
                to: b.from + length
            }), (c, by)=>{
            const from = Math.max(0, Math.min(1435, c.from + by));
            c.to += from - c.from;
            c.from = from;
            show(c);
        }, done, node);
        return node;
    }
    drag(handle, begin, move, done, moving = handle) {
        handle.addEventListener('pointerdown', (e)=>{
            if (e.button !== 0) return;
            e.preventDefault();
            e.stopPropagation();
            const perPixel = (this.span[1] - this.span[0]) / this.line.clientWidth;
            let x = e.clientX, moved = false;
            const it = begin();
            this.dragging = true;
            handle.setPointerCapture(e.pointerId);
            const go = (ev)=>{
                const by = Math.round((ev.clientX - x) * perPixel / 5) * 5;
                if (!by) return;
                x += by / perPixel;
                moved = true;
                moving.classList.add('bt-plan-dragging');
                move(it, by);
            };
            const stop = (ev)=>{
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
    drawRules() {
        const ids = new Set(this.data.rules.map((r)=>r.id));
        for (const [id, card] of this.rules)if (!ids.has(id)) {
            card.node.remove();
            this.rules.delete(id);
        }
        for (const r of this.data.rules){
            let card = this.rules.get(r.id);
            if (card && card.kind !== r.kind) {
                card.node.remove();
                card = null;
            }
            if (!card) {
                card = this.ruleCard(r);
                this.rules.set(r.id, card);
                this.list.append(card.node);
            }
            card.show(r);
        }
        this.empty ??= el('div', 'bt-plan-muted', {}, 'None yet. Add one, or tell the chat how you want your day to look.');
        if (this.data.rules.length) this.empty.remove();
        else this.list.append(this.empty);
    }
    ruleCard(r) {
        const fills = [];
        const field = (name, attrs, read, value)=>{
            const input = el('input', `bt-plan-input ${attrs.class || ''}`, {
                ...attrs,
                class: null,
                'data-field': name
            });
            input.addEventListener('change', ()=>{
                const v = read(input);
                if (v !== null) this.send('set', r.id, [
                    name,
                    v
                ]);
            });
            fills.push((x)=>{
                if (input !== document.activeElement || input.type === 'number') input.value = value(x);
            });
            return input;
        };
        const number = (name, label, min)=>field(name, {
                type: 'number',
                min,
                max: 1440,
                'aria-label': label
            }, (i)=>i.value === '' ? null : Math.round(Number(i.value)), (x)=>x[name]);
        const words = (text)=>el('span', 'bt-plan-muted', {}, text);
        const enabled = el('input', '', {
            type: 'checkbox',
            title: 'On or off',
            'data-field': 'enabled'
        });
        enabled.addEventListener('change', ()=>this.send('set', r.id, [
                'enabled',
                enabled.checked
            ]));
        const title = field('title', {
            type: 'text',
            class: 'bt-plan-title',
            'aria-label': 'Title'
        }, (i)=>i.value.trim() || null, (x)=>x.title);
        const limits = el('span', 'bt-plan-limits');
        const days = el('span', 'bt-plan-weekdays', {
            role: 'group',
            'aria-label': 'Weekdays'
        }, ...WEEKDAYS.map((label, i)=>{
            const b = el('button', '', {
                type: 'button',
                'data-day': i + 1
            }, label);
            b.addEventListener('click', ()=>{
                const now = card.days.includes(i + 1) ? card.days.filter((d)=>d !== i + 1) : [
                    ...card.days,
                    i + 1
                ].sort();
                if (now.length) this.send('set', r.id, [
                    'days',
                    now
                ]);
            });
            return b;
        }));
        const __long = el('span', 'bt-plan-row');
        const when = r.kind === 'at' ? [
            words('At'),
            field('time', {
                type: 'time',
                'aria-label': 'Starts at'
            }, (i)=>i.value || null, (x)=>clock(x.time)),
            words('for'),
            number('minutes', 'Minutes', 1),
            words('min')
        ] : [
            words('After'),
            number('work', 'Minutes of work', 5),
            words('min of work,'),
            number('minutes', 'Minutes', 1),
            words('min'),
            __long
        ];
        if (r.kind === 'every') {
            const on = el('input', '', {
                type: 'checkbox',
                'data-field': 'longer'
            });
            on.addEventListener('change', ()=>this.send('set', r.id, [
                    'long_nth',
                    on.checked ? 4 : 0
                ]));
            const some = el('span', 'bt-plan-row', {}, number('long_nth', 'Which one is longer', 2), words('breaks,'), number('long_minutes', 'Minutes of the longer one', 1), words('min'));
            __long.append(el('label', 'bt-plan-toggle', {}, on, words('a longer one every')), some);
            fills.push((x)=>{
                on.checked = x.long_nth > 0;
                some.style.display = x.long_nth > 0 ? '' : 'none';
            });
        }
        const message = field('message', {
            type: 'text',
            class: 'bt-plan-message',
            placeholder: 'What to do in the break (optional)',
            'aria-label': 'Message'
        }, (i)=>i.value, (x)=>x.message);
        const remove = button('Remove', 'ghost', '', ()=>this.once ? this.send('leave_out', r.id, this.day.date) : this.send('remove', r.id));
        const node = el('div', 'bt-plan-rule', {
            'data-rule': r.id
        }, el('div', 'bt-plan-row', {}, enabled, title, limits, remove), el('div', 'bt-plan-row', {}, ...when, el('span', 'bt-plan-spacer'), days), el('div', 'bt-plan-row', {}, message));
        const card = {
            node,
            kind: r.kind,
            days: [],
            show: (x)=>{
                card.days = x.days.length ? x.days : [
                    1,
                    2,
                    3,
                    4,
                    5,
                    6,
                    7
                ];
                enabled.checked = x.enabled;
                node.classList.toggle('bt-plan-rule-off', !x.enabled);
                remove.textContent = this.once ? `Not on ${this.day.long}` : 'Remove';
                remove.title = this.once ? 'Leave it out on this day only' : 'Remove it from the plan';
                limits.textContent = x.limits;
                limits.style.display = x.limits ? '' : 'none';
                for (const b of days.children)b.setAttribute('aria-pressed', String(card.days.includes(Number(b.dataset.day))));
                for (const fill of fills)fill(x);
            }
        };
        return card;
    }
    drawMore() {
        const { always , saver  } = this.data;
        const box = el('input', '', {
            type: 'checkbox',
            'data-field': 'always'
        });
        box.checked = always;
        box.addEventListener('change', ()=>this.send('always', 0, box.checked));
        this.more.replaceChildren(el('label', 'bt-plan-toggle', {
            title: 'Breaks after so much work also come when you work outside your work hours'
        }, box, 'Regular breaks also outside work hours'), el('span', 'bt-plan-spacer'), el('span', 'bt-plan-muted', {
            title: 'Drawn over the break screen once the mouse rests'
        }, 'Screensaver'), choice(SAVERS1, saver, (v)=>this.send('saver', 0, v), 'bt-plan-saver'), ...saver ? [
            button('Try it', 'ghost', 'Full screen, until you click or press a key', ()=>preview(saver))
        ] : []);
    }
}
function preview(name) {
    const canvas = el('canvas'), root = el('div', 'bt-plan-preview', {}, canvas);
    document.body.append(root);
    const stop = run(name, canvas);
    const end = ()=>{
        window.removeEventListener('keydown', end, true);
        document.removeEventListener('fullscreenchange', left);
        stop();
        if (document.fullscreenElement === root) document.exitFullscreen();
        root.remove();
    };
    const left = ()=>{
        if (document.fullscreenElement !== root) end();
    };
    root.addEventListener('click', end);
    window.addEventListener('keydown', end, true);
    root.requestFullscreen().then(()=>document.addEventListener('fullscreenchange', left), (e)=>console.warn('no full screen for the preview:', e.message));
}
export { Planner as Planner };

