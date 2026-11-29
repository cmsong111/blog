(function () {
  'use strict';

  function moveLanguageSwitcher() {
    var link = document.getElementById('language-switcher');
    var sidebarBottom = document.querySelector('#sidebar .sidebar-bottom');
    if (!link || !sidebarBottom) return;

    var border = sidebarBottom.querySelector('.icon-border');
    sidebarBottom.insertBefore(link, border || sidebarBottom.firstChild);
  }

  if (document.readyState === 'loading') {
    document.addEventListener('DOMContentLoaded', moveLanguageSwitcher);
  } else {
    moveLanguageSwitcher();
  }
})();
