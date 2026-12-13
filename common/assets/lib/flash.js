export default class flash {
	constructor() {
		let el = document.querySelector('aside#flash');
		if (!el) {
			el = document.createElement('aside');
			el.id = 'flash';
			el.style = `
position: fixed;
top: 7px;
left: 7px;
z-index: 9999;`;

			document.body.prepend(el);
		}

		this.el = el;
	}

	push(e) {
		const colors = this.e_colors(e.type);
		const timeout = isFinite(e.timeout) ? e.timeout : this.e_timeout(e.type);
		const item_el = this.e_element(e, colors);

		if (timeout > 0)
			setTimeout(function() { item_el.remove(); }, timeout);

		this.el.prepend(item_el);

		return this;
	}

	clear() {
		this.el.innerHTML = "";

		return this;
	}

	e_element(e, colors) {
		const d = document.createElement('div');
		d.className = "flash-item";
		let html = '';

		if (e.title)
			html += `<strong class="flash-title">${e.title}</strong>`;

		if (e.title && e.message)
			html += '<br>';

		html += `<pre class="flash-message">${e.message ?? ''}</pre>`;

		d.innerHTML = html;
		d.style = `
margin-bottom: 10px;
padding: 20px 20px 10px;
`;

		for (const c in colors)
			d.style[c] = colors[c];

		d.addEventListener('click', _ => d.remove());

		return d;
	}

	e_timeout(type) {
		let t;

		switch (type) {
		case "error":
			t = 0;
			break;

		case "warn":
		case "info":
			t = 10000;
			break;

		case "success":
			t = 1000;
			break;

		default:
			t = 5000;
			break;
		};

		return t;
	}

	e_colors(type) {
		let bc, c, b;

		switch (type) {
		case "error":
			bc = '#f8d7da';
			c = '#842029';
			b = '#f5c2c7';
			break;

		case "warn":
			bc = '#fff3cd';
			c = '#664d03';
			b = '#ffecb5';
			break;

		case "info":
			bc = '#cff4fc';
			c = '#055160';
			b = '#b6effb';
			break;

		case "success":
			bc = '#d1e7dd';
			c = '#0f5132';
			b = '#badbcc';
			break;

		default:
			bc = '#e2e3e5';
			c = '#41464b';
			b = '#d3d6d8';
		};

		return { "background-color": bc, "color": c, "border": `1px solid ${b}`, "border-radius": "2px" };
	}
}
