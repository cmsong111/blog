/**
 * 남주의 커밋로그(namju.kim) 사이드바 언어 전환 버튼 주입 스크립트
 * - Chirpy 원본 _includes/sidebar.html을 오버라이드하지 않고,
 *   사이드바 하단 구분점(.icon-border) 왼쪽(시스템 설정 그룹: 테마 토글 옆)에
 *   한/영 언어 전환 버튼을 주입합니다.
 */
(function () {
  'use strict';

  function injectLanguageSwitcher() {
    if (document.getElementById('language-switcher')) {
      return;
    }

    var meta = document.querySelector('meta[name="language-switcher"]');
    var sidebarBottom = document.querySelector('#sidebar .sidebar-bottom');
    if (!meta || !sidebarBottom) {
      return;
    }

    var href = meta.getAttribute('content');
    var targetLang = meta.getAttribute('data-lang') || '';
    var label = meta.getAttribute('data-label') || '';
    if (!href) {
      return;
    }

    var link = document.createElement('a');
    link.id = 'language-switcher';
    link.href = href;
    if (targetLang) {
      link.setAttribute('hreflang', targetLang);
    }
    if (label) {
      link.setAttribute('aria-label', label);
      link.setAttribute('title', label);
    }

    var icon = document.createElement('i');
    icon.className = 'fas fa-globe';
    icon.setAttribute('aria-hidden', 'true');
    link.appendChild(icon);

    var border = sidebarBottom.querySelector('.icon-border');
    if (border) {
      sidebarBottom.insertBefore(link, border);
    } else {
      sidebarBottom.insertBefore(link, sidebarBottom.firstChild);
    }
  }

  if (document.readyState === 'loading') {
    document.addEventListener('DOMContentLoaded', injectLanguageSwitcher);
  } else {
    injectLanguageSwitcher();
  }
})();
