(function () {
  try {
    var s = localStorage.getItem('theme');
    var p = window.matchMedia('(prefers-color-scheme: dark)').matches;
    if (s === 'dark' || (s !== 'light' && p)) document.documentElement.classList.add('dark');
  } catch (e) {
    // Storage can be blocked; the default light theme is fine then.
  }
})();
