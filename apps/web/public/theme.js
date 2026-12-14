// Runs before first paint on every page: apply a saved light/dark choice (the system decides
// otherwise) and note the visitor's platform so the right download and install steps show.
(function () {
  var root = document.documentElement;
  try {
    var saved = localStorage.getItem('foveo-theme');
    if (saved === 'light' || saved === 'dark') root.dataset.theme = saved;
  } catch (e) {}
  var nav = navigator, ua = nav.userAgent || '', platform = nav.platform || '';
  var touchMac = /Mac/.test(platform) && nav.maxTouchPoints > 1;
  var os = 'linux';
  if (/iPhone|iPad|iPod|Android|Mobile/i.test(ua) || touchMac) os = 'mobile';
  else if (/Mac/i.test(platform) || /Macintosh|Mac OS X/.test(ua)) os = 'macos';
  root.dataset.os = os;
})();

// Any [data-theme-toggle] button flips light and dark. Choosing what the system already shows
// forgets the choice, so the page follows the system again.
document.addEventListener('click', function (event) {
  var button = event.target instanceof Element && event.target.closest('[data-theme-toggle]');
  if (!button) return;
  var root = document.documentElement;
  var system = matchMedia('(prefers-color-scheme: dark)').matches ? 'dark' : 'light';
  var next = (root.dataset.theme || system) === 'dark' ? 'light' : 'dark';
  try {
    if (next === system) localStorage.removeItem('foveo-theme');
    else localStorage.setItem('foveo-theme', next);
  } catch (e) {}
  if (next === system) delete root.dataset.theme;
  else root.dataset.theme = next;
});
