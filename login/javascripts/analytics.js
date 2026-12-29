// Production account pages use the same Hotjar and Google Tag Manager as the
// website. Staging and local development leave both disabled.
(function() {
	if (!window.SUPABASE?.analytics) return;
	if (location.hostname.match(/(localhost|linux)/)) return;

	(function(h, o, t, j, a, r) {
		h.hj = h.hj || function() { (h.hj.q = h.hj.q || []).push(arguments); };
		h._hjSettings = { hjid: 3705822, hjsv: 6 };
		a = o.getElementsByTagName('head')[0];
		r = o.createElement('script');
		r.async = 1;
		r.src = t + h._hjSettings.hjid + j + h._hjSettings.hjsv;
		a.appendChild(r);
	})(window, document, 'https://static.hotjar.com/c/hotjar-', '.js?sv=');

	(function(w, d, s, l, i) {
		w[l] = w[l] || [];
		w[l].push({ 'gtm.start': new Date().getTime(), event: 'gtm.js' });
		const f = d.getElementsByTagName(s)[0];
		const dl = l !== 'dataLayer' ? '&l=' + l : '';
		const j = d.createElement(s);
		j.async = true;
		j.src = 'https://www.googletagmanager.com/gtm.js?id=' + i + dl;
		f.parentNode.insertBefore(j, f);
	})(window, document, 'script', 'dataLayer', 'GTM-NG4BMQQ');
})();
