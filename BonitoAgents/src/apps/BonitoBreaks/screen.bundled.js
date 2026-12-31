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
const FISH = 3;
const REST_MS = 7000;
const MESSAGES = [
    'Stand up and stretch.',
    'Look out of the window for a while.',
    'Get yourself a glass of water.',
    'Walk a few steps.',
    'Close your eyes and take ten slow breaths.',
    'Roll your shoulders, then your neck.'
];
const PURRS = [
    'Purr.',
    'Purrrr. A bit to the left.',
    'Mrrrow!',
    'Purrrrrrr.',
    'Fine. Your keyboard is warm now.'
];
const FACES = [
    '🐈',
    '😺',
    '😸',
    '😽',
    '😻'
];
function el(tag, className, text = '') {
    const node = document.createElement(tag);
    if (className) node.className = className;
    node.textContent = text;
    return node;
}
const clock = (seconds)=>{
    const s = Math.max(0, Math.ceil(seconds)), h = Math.floor(s / 3600), m = Math.floor(s / 60) % 60;
    const two = (n)=>String(n).padStart(2, '0');
    return h ? `${h}:${two(m)}:${two(s % 60)}` : `${m}:${two(s % 60)}`;
};
class BreakScreen {
    constructor(root, state, act){
        this.act = act;
        this.root = root;
        this.build();
        state.on((value)=>this.show(value));
        this.show(state.value);
        this.reportUse();
    }
    send(action, value = null) {
        this.act.notify([
            action,
            value
        ]);
    }
    reportUse() {
        let last = 0;
        const used = ()=>{
            if (Date.now() - last < 20000 || !this.root.isConnected) return;
            last = Date.now();
            this.send('active', -new Date().getTimezoneOffset());
        };
        for (const name of [
            'pointermove',
            'pointerdown',
            'keydown',
            'wheel',
            'touchmove'
        ])window.addEventListener(name, used, {
            passive: true,
            capture: true
        });
        used();
    }
    build() {
        const d = this.dialog = el('dialog', 'bt-break');
        d.tabIndex = -1;
        d.setAttribute('aria-label', 'Break');
        d.setAttribute('closedby', 'none');
        this.stage = el('div', 'bt-break-stage');
        this.full = el('button', 'bt-break-full', 'Full screen');
        this.full.type = 'button';
        this.full.addEventListener('click', ()=>this.goFullscreen());
        const text = el('div', 'bt-break-text');
        text.append(this.title = el('div', 'bt-break-title'), this.left = el('div', 'bt-break-left'), this.until = el('div', 'bt-break-until'), this.message = el('div', 'bt-break-message'));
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
        for (const b of [
            this.petButton,
            this.fishButton
        ])b.type = 'button';
        buttons.append(this.petButton, this.fishButton);
        foot.append(this.says, buttons);
        this.stage.append(text, this.field, foot, this.full);
        d.append(this.stage);
        for (const name of [
            'pointerdown',
            'keydown'
        ])d.addEventListener(name, ()=>this.wake());
        let at = '';
        d.addEventListener('pointermove', (e)=>{
            const here = `${e.clientX},${e.clientY}`;
            if (at && here !== at) this.wake();
            at = here;
        });
        this.cat.addEventListener('click', ()=>this.pet());
        this.petButton.addEventListener('click', ()=>this.pet());
        this.fishButton.addEventListener('click', ()=>this.feed());
        d.addEventListener('cancel', (e)=>e.preventDefault());
        for (const name of [
            'keydown',
            'keyup',
            'keypress'
        ])d.addEventListener(name, (e)=>{
            if (e.key === 'Escape') e.preventDefault();
            e.stopPropagation();
        });
        d.addEventListener('close', ()=>{
            if (this.running) this.openDialog();
        });
        this.soon = el('div', 'bt-break-soon');
        this.soon.setAttribute('role', 'status');
        this.soon.hidden = true;
        this.root.append(d, this.soon);
    }
    show(value) {
        this.value = value;
        this.ends = performance.now() + 1000 * (value.left || 0);
        this.soon.hidden = value.phase !== 'soon';
        clearInterval(this.ticker);
        if (value.phase !== 'none') this.ticker = setInterval(()=>this.tick(), 250);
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
        clearInterval(this.ticker);
        this.close();
        this.soon.hidden = true;
    }
    wake() {
        this.stopSaver();
        clearTimeout(this.resting);
        if (this.running && this.value.saver) this.resting = setTimeout(()=>this.startSaver(), REST_MS);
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
    async goFullscreen() {
        try {
            await this.stage.requestFullscreen();
        } catch (e) {
            console.warn('no full screen for the break:', e.message);
        }
        if (this.value.saver) this.startSaver();
    }
    label() {
        const more = 5 - this.pets, fish = 3 - this.fish;
        this.petButton.textContent = `Pet the cat to skip this break (${more} more)`;
        this.fishButton.textContent = `🐟 Give it a fish for 5 more minutes (${fish} more)`;
        this.cat.setAttribute('aria-label', `Pet the cat, ${more} more to skip this break`);
    }
    float(what) {
        const node = el('div', 'bt-break-float', what);
        this.field.append(node);
        node.addEventListener('animationend', ()=>node.remove());
    }
    hop() {
        const at = Number(this.field.style.getPropertyValue('--at'));
        const next = 0.08 + 0.84 * Math.random();
        this.field.style.setProperty('--at', String(Math.abs(next - at) < 0.2 ? at < 0.5 ? at + 0.3 : at - 0.3 : next));
        this.cat.classList.remove('bt-break-hop');
        void this.cat.offsetWidth;
        this.cat.classList.add('bt-break-hop');
        this.cat.addEventListener('animationend', ()=>this.cat.classList.remove('bt-break-hop'), {
            once: true
        });
    }
    pet() {
        if (!this.running) return;
        this.float('❤️');
        this.says.textContent = PURRS[this.pets];
        this.face.textContent = FACES[this.pets % FACES.length];
        this.pets += 1;
        this.sleepyAgain();
        if (this.pets >= 5) {
            this.leave('skip');
            return;
        }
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
        if (this.fish >= 3) {
            this.leave('postpone');
            return;
        }
        this.label();
    }
    sleepyAgain() {
        clearTimeout(this.sleepy);
        this.sleepy = setTimeout(()=>{
            if (!this.running) return;
            this.pets = this.fish = 0;
            this.face.textContent = FACES[0];
            this.says.textContent = 'The cat fell asleep on your keyboard again.';
            this.label();
        }, 15000);
    }
    leave(action) {
        clearTimeout(this.sleepy);
        this.send(action);
        this.close();
    }
}
export { BreakScreen as BreakScreen };

