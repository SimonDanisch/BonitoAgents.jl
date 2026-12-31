// deno-fmt-ignore-file
// deno-lint-ignore-file
// This code was bundled using `deno bundle` and it's not recommended to edit it manually

const PRIORITIES = [
    [
        'high',
        'High'
    ],
    [
        'normal',
        'Normal'
    ],
    [
        'low',
        'Low'
    ]
];
const ICONS = {
    fold: '<path d="M4 6l4 4 4-4"/>',
    folder: '<path d="M2 4.5h4l1.5 2H14v6.5H2z"/>',
    chat: '<path d="M2.5 3h11v7.5H7L4 13v-2.5H2.5z"/>',
    plus: '<path d="M8 3.5v9M3.5 8h9"/>',
    edit: '<path d="M3 13l.6-2.8L10.7 3l2.3 2.3-7.2 7.1z"/>',
    start: '<path d="M5 3.5l7.5 4.5L5 12.5z"/>',
    grip: '<path d="M6 4v.01M10 4v.01M6 8v.01M10 8v.01M6 12v.01M10 12v.01" stroke-width="2.2"/>'
};
function el(tag, className, attrs = {}, ...children) {
    const node = document.createElement(tag);
    if (className) node.className = className;
    for (const [k, v] of Object.entries(attrs)){
        if (v === true) node.setAttribute(k, '');
        else if (v !== false && v !== null && v !== undefined) node.setAttribute(k, v);
    }
    node.append(...children);
    return node;
}
function icon(name) {
    const span = el('span', 'bt-todo-icon', {
        'aria-hidden': 'true'
    });
    span.innerHTML = `<svg viewBox="0 0 16 16" width="15" height="15" fill="none" stroke="currentColor" ` + `stroke-width="1.5" stroke-linecap="round" stroke-linejoin="round">${ICONS[name]}</svg>`;
    return span;
}
const button = (label, kind, what, title, attrs = {})=>el('button', `bw-btn bw-btn-sm bw-btn-${kind}`, {
        type: 'button',
        'data-do': what,
        title,
        ...attrs
    }, label);
class TodoPanel {
    constructor(root, data, archive, act){
        this.root = root;
        this.act = act;
        this.data = data.value;
        this.archived = [];
        this.view = 'open';
        this.showDone = false;
        this.query = '';
        this.editing = null;
        this.adding = null;
        this.rows = new Map();
        this.count = {
            open: el('span', 'bt-todo-count'),
            triage: el('span', 'bt-todo-count'),
            archive: el('span', 'bt-todo-count')
        };
        const tab = (view, label)=>el('button', 'bt-todo-tab', {
                type: 'button',
                'data-view': view
            }, label, this.count[view]);
        this.tabs = el('div', 'bt-todo-tabs', {
            role: 'group',
            'aria-label': 'View'
        }, tab('open', 'Open'), tab('triage', 'Triage'), tab('archive', 'Archive'));
        this.doneBox = el('input', 'bt-todo-showdone', {
            type: 'checkbox'
        });
        this.doneToggle = el('label', 'bt-todo-toggle', {}, this.doneBox, 'Show done');
        this.filter = el('input', 'bt-todo-input bt-todo-filter', {
            type: 'search',
            placeholder: 'Filter…',
            'aria-label': 'Filter'
        });
        this.input = el('input', 'bt-todo-input', {
            type: 'text',
            placeholder: 'Add a to-do…',
            autocomplete: 'off',
            'aria-label': 'Add a to-do'
        });
        this.form = el('form', 'bt-todo-add', {}, this.input, el('button', 'bw-btn', {
            type: 'submit'
        }, 'Add'));
        this.head = el('div', 'bt-todo-head');
        this.list = el('div', 'bt-todo-list');
        root.replaceChildren(el('div', 'bt-todo-bar', {}, this.tabs, this.doneToggle, this.filter), this.form, this.head, this.list);
        data.on((value)=>{
            this.data = value;
            this.render();
            if (this.view === 'archive') this.askArchive();
        });
        archive.on((value)=>{
            this.archived = value;
            this.render();
        });
        this.listen();
        this.render();
    }
    send(action, id = 0, value = null) {
        this.act.notify([
            action,
            id,
            value
        ]);
    }
    askArchive() {
        this.send('archive', 0, this.query);
    }
    row(id) {
        return this.data.rows.find((r)=>r.id === id);
    }
    listen() {
        this.tabs.addEventListener('click', (e)=>{
            const b = e.target.closest('[data-view]');
            if (!b) return;
            this.view = b.dataset.view;
            if (this.view === 'archive') this.askArchive();
            this.render();
        });
        this.doneBox.addEventListener('change', ()=>{
            this.showDone = this.doneBox.checked;
            this.render();
        });
        this.filter.addEventListener('input', ()=>{
            this.query = this.filter.value.trim().toLowerCase();
            this.view === 'archive' ? this.askArchive() : this.render();
        });
        this.form.addEventListener('submit', (e)=>{
            e.preventDefault();
            this.addFrom(this.input, 0);
        });
        this.root.addEventListener('click', (e)=>{
            const b = e.target.closest('[data-do]');
            if (b) this[b.dataset.do](rowId(b), b);
        });
        this.root.addEventListener('keydown', (e)=>{
            if (e.key === 'Enter' && e.target.matches('.bt-todo-body[tabindex]')) this.edit(rowId(e.target));
        });
        this.list.addEventListener('change', (e)=>{
            if (e.target.matches('.bt-todo-check')) this.send('check', rowId(e.target), e.target.checked);
        });
        this.listenDrag();
    }
    addFrom(input, parent) {
        const text = input.value.trim();
        if (!text) return;
        this.send('add', parent, text);
        input.value = '';
    }
    fold(id) {
        const row = this.row(id);
        row.folded = !row.folded;
        this.send('fold', id, row.folded);
        this.render();
    }
    edit(id) {
        this.editing = id;
        this.adding = null;
        this.render();
        this.editor?.querySelector('textarea').focus();
    }
    addBelow(id) {
        const row = this.row(id);
        if (row.folded) this.fold(id);
        this.editing = null;
        this.openAdder({
            parent: id,
            depth: row.depth + 1
        });
    }
    open(id, b) {
        this.send('open', id, b.dataset.value);
    }
    start(id) {
        this.closeEditor();
        this.send('start', id);
    }
    drop(id) {
        this.closeEditor();
        this.send('drop', id);
    }
    restore(id) {
        this.send('restore', id);
    }
    remove(id) {
        if (confirm('Delete this to-do for good, with everything below it?')) this.send('delete', id);
    }
    keep(id) {
        this.send('keep', id);
    }
    finish(id) {
        this.send('check', id, true);
    }
    prioritize(id, b) {
        this.send('edit', id, {
            priority: b.dataset.value
        });
    }
    accept(id, b) {
        this.send('decide', id, [
            b.dataset.value,
            true
        ]);
    }
    dismiss(id, b) {
        this.send('decide', id, [
            b.dataset.value,
            false
        ]);
    }
    acceptAll() {
        this.send('accept_all');
    }
    triage() {
        this.send('triage');
    }
    render() {
        const { rows , triage , archived  } = this.data;
        const open = rows.filter((r)=>r.kind === 'item' && !r.done).length;
        this.count.open.textContent = open || '';
        this.count.triage.textContent = triage.length || '';
        this.count.triage.classList.toggle('bt-todo-count-due', triage.length > 0);
        this.count.archive.textContent = archived || '';
        for (const b of this.tabs.children)b.setAttribute('aria-pressed', String(b.dataset.view === this.view));
        this.doneToggle.style.display = this.form.style.display = this.view === 'open' ? '' : 'none';
        this.head.replaceChildren(...this.headline());
        this.head.style.display = this.head.childElementCount ? '' : 'none';
        this.sync(this[this.view + 'Rows']());
    }
    headline() {
        if (this.view !== 'triage') return [];
        const proposed = this.data.triage.reduce((n, t)=>n + t.suggestions.length, 0);
        const parts = [
            el('span', '', {}, proposed ? `${proposed} suggestion${proposed === 1 ? '' : 's'} from the agent.` : 'Decide what matters, or let the To-do chat\'s agent go through the list and make suggestions.')
        ];
        if (proposed) parts.push(button('Accept all', '', 'acceptAll', 'Carry out every suggestion'));
        parts.push(button(proposed ? 'Ask again' : 'Ask the agent', 'secondary', 'triage', 'Sends the To-do chat\'s agent a message; it proposes, you decide'));
        return parts;
    }
    openRows() {
        const all = this.data.rows, shown = new Set();
        const byId = new Map(all.map((r)=>[
                r.id,
                r
            ]));
        const above = (r)=>{
            const up = [];
            for(let p = byId.get(r.parent); p; p = byId.get(p.parent))up.push(p);
            return up;
        };
        const matches = (r)=>`${r.text} ${r.details || ''} #${r.id}`.toLowerCase().includes(this.query);
        const left = (r)=>this.showDone ? r.parts > 0 : r.parts > r.parts_done;
        for (const r of all){
            if (r.kind !== 'item' ? !left(r) : r.done && !this.showDone) continue;
            const up = above(r);
            if (!this.query) {
                if (!up.some((p)=>p.folded)) shown.add(r.id);
            } else if (r.kind === 'item' && [
                r,
                ...up
            ].some(matches)) {
                for (const p of [
                    r,
                    ...up
                ])shown.add(p.id);
            }
        }
        if (this.editing !== null && !shown.has(this.editing)) this.closeEditor(false);
        const wanted = all.filter((r)=>shown.has(r.id)).map((r)=>({
                ...r,
                foldable: left(r)
            }));
        const out = [];
        const adder = this.adding && byId.has(this.adding.parent) ? this.adding : null;
        wanted.forEach((r, i)=>{
            out.push(r.id === this.editing ? {
                key: `edit:${r.id}`,
                seen: '',
                build: ()=>this.buildEditor(r)
            } : {
                key: `row:${r.id}`,
                seen: JSON.stringify(r),
                build: ()=>r.kind === 'item' ? itemRow(r) : entryRow(r)
            });
            if (adder) {
                const next = wanted[i + 1];
                const inside = r.id === adder.parent || this.isBelow(byId, r, adder.parent);
                if (inside && !(next && this.isBelow(byId, next, adder.parent))) out.push({
                    key: 'add',
                    seen: '',
                    build: ()=>this.buildAdder()
                });
            }
        });
        if (!out.length) out.push(empty(this.query ? 'Nothing matches.' : all.length ? 'All done.' : 'Nothing to do yet. Add something above, or ask any chat to.'));
        return out;
    }
    isBelow(byId, r, id) {
        for(let p = byId.get(r.parent); p; p = byId.get(p.parent))if (p.id === id) return true;
        return false;
    }
    triageRows() {
        const shown = this.data.triage.filter((t)=>!this.query || `${t.text} ${t.path}`.toLowerCase().includes(this.query));
        return shown.length ? shown.map((t)=>({
                key: `triage:${t.id}`,
                seen: JSON.stringify(t),
                build: ()=>triageCard(t)
            })) : [
            empty(this.query ? 'Nothing matches.' : 'Nothing to decide.')
        ];
    }
    archiveRows() {
        return this.archived.length ? this.archived.map((t)=>({
                key: `archive:${t.id}`,
                seen: JSON.stringify(t),
                build: ()=>archiveCard(t)
            })) : [
            empty(this.query ? 'Nothing matches.' : 'Finished to-dos come here after a week.')
        ];
    }
    sync(wanted) {
        const keys = new Set(wanted.map((w)=>w.key));
        for (const [key, r] of this.rows){
            if (!keys.has(key)) {
                r.node.remove();
                this.rows.delete(key);
            }
        }
        let at = this.list.firstElementChild;
        for (const w of wanted){
            let r = this.rows.get(w.key);
            if (!r || r.seen !== w.seen) {
                const node = w.build();
                if (r) {
                    if (at === r.node) at = node;
                    r.node.replaceWith(node);
                }
                r = {
                    node,
                    seen: w.seen
                };
                this.rows.set(w.key, r);
            }
            if (r.node === at) at = at.nextElementSibling;
            else this.list.insertBefore(r.node, at);
        }
    }
    openAdder(where) {
        this.adding = where;
        this.rows.get('add')?.node.style.setProperty('--depth', where.depth);
        this.render();
        this.rows.get('add')?.node.querySelector('input').focus();
    }
    buildAdder() {
        const input = el('input', 'bt-todo-input', {
            type: 'text',
            autocomplete: 'off',
            placeholder: 'Add below… (Tab: one deeper, Esc: close)'
        });
        const form = el('form', 'bt-todo-add', {}, input);
        form.style.setProperty('--depth', this.adding.depth);
        form.addEventListener('submit', (e)=>{
            e.preventDefault();
            this.addFrom(input, this.adding.parent);
        });
        input.addEventListener('keydown', (e)=>{
            if (e.key === 'Escape') {
                this.adding = null;
                this.render();
            } else if (e.key === 'Tab') {
                e.preventDefault();
                this.shiftAdder(e.shiftKey ? -1 : 1);
            }
        });
        input.addEventListener('blur', ()=>setTimeout(()=>{
                if (input.value.trim() || input === document.activeElement || !form.isConnected) return;
                this.adding = null;
                this.render();
            }, 150));
        return form;
    }
    shiftAdder(by) {
        const { parent , depth  } = this.adding;
        if (by > 0) {
            const last = this.data.rows.filter((r)=>r.parent === parent && r.kind === 'item' && !r.done).pop();
            if (last) this.openAdder({
                parent: last.id,
                depth: depth + 1
            });
        } else {
            const up = this.row(parent)?.parent;
            if (up) this.openAdder({
                parent: up,
                depth: depth - 1
            });
        }
    }
    get editor() {
        return this.rows.get(`edit:${this.editing}`)?.node;
    }
    closeEditor(render = true) {
        this.editing = null;
        if (render) this.render();
    }
    buildEditor(r) {
        const text = el('textarea', 'bt-todo-input bt-todo-edit-text', {
            rows: 1,
            'aria-label': 'To-do'
        });
        const details = el('textarea', 'bt-todo-input bt-todo-edit-details', {
            rows: 2,
            placeholder: 'Details',
            'aria-label': 'Details'
        });
        text.value = r.text;
        details.value = r.details;
        const priority = el('div', 'bt-todo-priority', {
            role: 'group',
            'aria-label': 'Priority'
        }, ...PRIORITIES.map(([p, label])=>el('button', 'bt-todo-tab', {
                type: 'button',
                'data-priority': p,
                'aria-pressed': String(p === r.priority)
            }, el('span', 'bt-todo-dot', {
                'data-priority': p
            }), label)));
        priority.addEventListener('click', (e)=>{
            const b = e.target.closest('[data-priority]:not(.bt-todo-dot)');
            if (!b) return;
            const on = b.getAttribute('aria-pressed') !== 'true';
            for (const x of priority.children)x.setAttribute('aria-pressed', String(x === b && on));
        });
        const save = ()=>{
            const fields = {};
            const now = {
                text: text.value.trim(),
                details: details.value.trim(),
                priority: priority.querySelector('[aria-pressed="true"]')?.dataset.priority || ''
            };
            for (const k of Object.keys(now))if (now[k] !== r[k]) fields[k] = now[k];
            if (!now.text) {
                text.focus();
                return;
            }
            if (Object.keys(fields).length) this.send('edit', r.id, fields);
            this.closeEditor();
        };
        const node = el('div', 'bt-todo-editor', {
            'data-todo-id': r.id
        }, text, details, el('div', 'bt-todo-editor-row', {}, priority, el('span', 'bt-todo-spacer'), el('button', 'bw-btn bw-btn-sm bw-btn-secondary bt-todo-cancel', {
            type: 'button'
        }, 'Cancel'), el('button', 'bw-btn bw-btn-sm bt-todo-save', {
            type: 'button'
        }, 'Save')), el('div', 'bt-todo-editor-row', {}, button('Add below', 'ghost', 'addBelow', 'Split it into smaller to-dos'), r.done ? '' : button('Start chat', 'ghost', 'start', "Ask this chat's agent to start a chat for it in the right project"), el('span', 'bt-todo-spacer'), button('Remove', 'ghost', 'drop', 'Into the archive, with everything below it')));
        node.style.setProperty('--depth', r.depth);
        node.querySelector('.bt-todo-save').addEventListener('click', save);
        node.querySelector('.bt-todo-cancel').addEventListener('click', ()=>this.closeEditor());
        node.addEventListener('keydown', (e)=>{
            if (e.key === 'Escape') {
                e.stopPropagation();
                this.closeEditor();
            } else if (e.key === 'Enter' && (e.target === text || e.target === details && (e.ctrlKey || e.metaKey))) {
                e.preventDefault();
                save();
            }
        });
        return node;
    }
    listenDrag() {
        let dragged = null, target = null, where = '';
        const mark = (node, place)=>{
            if (target) target.classList.remove(`bt-todo-drop-${where}`);
            target = node;
            where = place;
            if (target) target.classList.add(`bt-todo-drop-${where}`);
        };
        const stop = ()=>{
            mark(null, '');
            dragged?.classList.remove('bt-todo-dragged');
            dragged = null;
        };
        const placeAt = (e)=>{
            const over = e.target.closest('.bt-todo-row');
            if (!dragged || !over || over === dragged) return null;
            const { rows  } = this.data, byId = new Map(rows.map((r)=>[
                    r.id,
                    r
                ]));
            const r = byId.get(rowId(over)), id = rowId(dragged);
            if (this.isBelow(byId, r, id)) return null;
            const box = over.getBoundingClientRect(), y = (e.clientY - box.top) / box.height;
            const beside = r.kind === 'item' || byId.get(id).kind !== 'item';
            return {
                over,
                r,
                place: !beside ? 'inside' : y < 0.28 ? 'before' : y > 0.72 ? 'after' : 'inside'
            };
        };
        this.list.addEventListener('dragstart', (e)=>{
            const grip = e.target.closest?.('.bt-todo-grip');
            if (!grip) return;
            dragged = grip.closest('.bt-todo-row');
            e.dataTransfer.effectAllowed = 'move';
            e.dataTransfer.setData('text/plain', dragged.querySelector('.bt-todo-text').textContent);
            e.dataTransfer.setDragImage(dragged, 20, 12);
            dragged.classList.add('bt-todo-dragged');
        });
        this.list.addEventListener('dragover', (e)=>{
            const p = placeAt(e);
            if (!p) {
                mark(null, '');
                return;
            }
            e.preventDefault();
            e.dataTransfer.dropEffect = 'move';
            if (p.over !== target || p.place !== where) mark(p.over, p.place);
        });
        this.list.addEventListener('drop', (e)=>{
            const p = placeAt(e);
            if (!p) return;
            e.preventDefault();
            const to = p.place === 'inside' ? {
                parent: p.r.id,
                beside: 0,
                after: true
            } : {
                parent: p.r.parent,
                beside: p.r.id,
                after: p.place === 'after'
            };
            this.send('move', rowId(dragged), to);
            stop();
        });
        this.list.addEventListener('dragend', stop);
    }
}
const rowId = (node)=>Number(node.closest('[data-todo-id]')?.dataset.todoId || 0);
const empty = (text)=>({
        key: `empty:${text}`,
        seen: '',
        build: ()=>el('div', 'bt-todo-empty', {}, text)
    });
const foldButton = (r)=>{
    const b = el('button', 'bt-todo-fold', {
        type: 'button',
        'data-do': 'fold',
        hidden: !r.foldable,
        'aria-expanded': String(!r.folded),
        title: r.folded ? 'Unfold' : 'Fold'
    });
    b.append(icon('fold'));
    return b;
};
const partsLabel = (r)=>el('span', 'bt-todo-parts', {
        title: `${r.parts_done} of ${r.parts} done`
    }, `${r.parts_done}/${r.parts}`);
const grip = ()=>el('span', 'bw-btn bw-btn-sm bw-btn-ghost bt-todo-grip', {
        draggable: 'true',
        title: 'Drag it somewhere else'
    }, icon('grip'));
function itemRow(r) {
    const check = el('input', 'bt-todo-check', {
        type: 'checkbox',
        'data-priority': r.priority,
        title: r.done ? 'Open it again' : r.priority ? `Check it off (${r.priority} priority)` : 'Check it off (no priority yet)'
    });
    check.checked = r.done;
    const body = el('div', 'bt-todo-body', {
        'data-do': 'edit',
        tabindex: 0,
        title: 'Click to edit'
    }, el('span', 'bt-todo-text', {}, r.text), el('span', 'bt-todo-id', {}, `#${r.id}`));
    if (r.details) body.append(el('div', 'bt-todo-details', {}, r.details));
    const meta = r.chats.map((c)=>el('button', 'bt-todo-chat', {
            type: 'button',
            'data-do': 'open',
            'data-value': c.id,
            title: 'Open this chat'
        }, c.title));
    if (r.done) meta.push(el('span', 'bt-todo-done-by', {}, r.done_label));
    body.append(el('div', 'bt-todo-meta', {}, ...meta));
    const actions = el('div', 'bt-todo-actions', {}, button(icon('plus'), 'ghost', 'addBelow', 'Add a to-do below it'), r.done ? '' : button(icon('start'), 'ghost', 'start', "Start a chat for it: this chat's agent picks the project", {
        'aria-label': 'Start chat'
    }), button(icon('edit'), 'ghost', 'edit', 'Edit'), grip());
    const row = el('div', 'bt-todo-row bt-todo-item' + (r.done ? ' bt-todo-item-done' : ''), {
        'data-todo-id': r.id
    }, foldButton(r), check, body, r.parts ? partsLabel(r) : '', actions);
    row.style.setProperty('--depth', r.depth);
    return row;
}
function entryRow(r) {
    const project = r.kind === 'project';
    const body = el('div', 'bt-todo-body', {
        title: r.title
    }, el('span', 'bt-todo-text', {}, r.text));
    if (r.sub) body.append(el('span', 'bt-todo-sub', {}, r.sub));
    body.append(partsLabel(r));
    const actions = el('div', 'bt-todo-actions', {}, r.chat ? button('Open chat', 'ghost', 'open', 'Open this chat', {
        'data-value': r.chat
    }) : '', button(icon('plus'), 'ghost', 'addBelow', 'Add a to-do here'), grip());
    const row = el('div', `bt-todo-row bt-todo-entry ${project ? 'bt-todo-project' : 'bt-todo-chatentry'}`, {
        'data-todo-id': r.id
    }, foldButton(r), icon(project ? 'folder' : 'chat'), body, actions);
    row.style.setProperty('--depth', r.depth);
    return row;
}
function triageCard(t) {
    const why = t.reasons.map((x)=>el('span', 'bt-todo-reason', {}, x));
    const settled = !t.reasons.includes('no priority');
    const card = el('div', 'bt-todo-card', {
        'data-todo-id': t.id
    });
    if (t.path) card.append(el('div', 'bt-todo-crumb', {}, t.path));
    card.append(el('div', '', {}, el('span', 'bt-todo-text', {}, t.text), el('span', 'bt-todo-id', {}, `#${t.id}`)));
    if (t.details) card.append(el('div', 'bt-todo-details', {}, t.details));
    if (why.length) card.append(el('div', 'bt-todo-meta', {}, ...why));
    for (const s of t.suggestions){
        card.append(el('div', 'bt-todo-suggestion', {
            'data-action': s.action
        }, el('div', '', {}, s.label, el('span', 'bt-todo-why', {}, s.reason ? ` · ${s.reason}` : '')), button('Accept', '', 'accept', 'Do that', {
            'data-value': s.action
        }), button('Dismiss', 'ghost', 'dismiss', 'Leave it as it is', {
            'data-value': s.action
        })));
    }
    card.append(el('div', 'bt-todo-editor-row', {}, el('div', 'bt-todo-priority', {
        role: 'group',
        'aria-label': 'Priority'
    }, ...PRIORITIES.map(([p, label])=>el('button', 'bt-todo-tab', {
            type: 'button',
            'data-do': 'prioritize',
            'data-value': p
        }, el('span', 'bt-todo-dot', {
            'data-priority': p
        }), label))), el('span', 'bt-todo-spacer'), settled && why.length ? button('Keep', 'secondary', 'keep', 'It still matters') : '', button('Done', 'secondary', 'finish', 'Check it off'), button('Drop', 'ghost', 'drop', 'No longer needed: into the archive')));
    return card;
}
function archiveCard(t) {
    const card = el('div', 'bt-todo-card' + (t.done ? ' bt-todo-item-done' : ''), {
        'data-todo-id': t.id
    });
    if (t.path) card.append(el('div', 'bt-todo-crumb', {}, t.path));
    card.append(el('div', '', {}, el('span', 'bt-todo-text', {}, t.text), el('span', 'bt-todo-id', {}, `#${t.id}`)), el('div', 'bt-todo-editor-row', {}, el('span', 'bt-todo-sub', {}, t.label), el('span', 'bt-todo-spacer'), button('Restore', 'secondary', 'restore', 'Open it again'), button('Delete', 'ghost', 'remove', 'Delete it for good')));
    return card;
}
export { TodoPanel as TodoPanel };

