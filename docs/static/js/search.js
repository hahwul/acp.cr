(function () {
  var searchData = null;
  var loading = false;
  var activeIndex = -1;
  var overlay = document.getElementById('searchOverlay');
  var input = document.getElementById('searchInput');
  var resultsEl = document.getElementById('searchResults');

  function loadSearchData() {
    if (searchData || loading) return;
    var base = document.querySelector('link[rel="stylesheet"][href*="/css/"]').href;
    var searchUrl = base.substring(0, base.indexOf('/css/')) + '/search.json';
    loading = true;
    fetch(searchUrl)
      .then(function (r) {
        if (!r.ok) throw new Error('Search index unavailable');
        return r.json();
      })
      .then(function (data) {
        loading = false;
        searchData = data;
        // Input can change while the shared request is in flight.
        if (overlay.classList.contains('active')) search(input.value);
      }, function () {
        loading = false;
        if (overlay.classList.contains('active') && input.value.trim()) {
          resultsEl.textContent = 'Search unavailable. Type to retry.';
        }
      });
  }

  window.openSearch = function () {
    overlay.classList.add('active');
    input.value = '';
    resultsEl.innerHTML = '';
    activeIndex = -1;
    input.focus();
    loadSearchData();
  };

  window.closeSearch = function () {
    overlay.classList.remove('active');
    activeIndex = -1;
  };

  document.addEventListener('keydown', function (e) {
    if ((e.metaKey || e.ctrlKey) && e.key === 'k') {
      e.preventDefault();
      if (overlay.classList.contains('active')) {
        closeSearch();
      } else {
        openSearch();
      }
    }
    if (e.key === 'Escape' && overlay.classList.contains('active')) {
      closeSearch();
    }
  });

  function escapeHtml(s) {
    var d = document.createElement('div');
    d.textContent = s;
    return d.innerHTML;
  }

  function highlightMatch(text, re) {
    return escapeHtml(text).replace(re, '<mark>$1</mark>');
  }

  function getSnippet(content, query, idx) {
    var start = Math.max(0, idx - 60);
    var end = Math.min(content.length, idx + query.length + 100);
    var snippet = content.substring(start, end).replace(/\s+/g, ' ').trim();
    if (start > 0) snippet = '...' + snippet;
    if (end < content.length) snippet = snippet + '...';
    return snippet;
  }

  function search(query) {
    var term = query.trim();
    if (!searchData || !term) {
      resultsEl.innerHTML = '';
      activeIndex = -1;
      return;
    }
    var q = term.toLowerCase();
    var results = [];
    for (var i = 0; i < searchData.length; i++) {
      // Equal scores keep their original order. A title prefix scores
      // at most 1000 and a content match at most 500.
      var cutoff = results.length === 10 ? results[9].score : -Infinity;
      if (cutoff === 1000) break;

      var item = searchData[i];
      var titleIdx = item.title.toLowerCase().indexOf(q);
      var contentIdx = null;
      var score;
      if (titleIdx !== -1) {
        // Only visible title hits need a content scan for their snippet.
        score = 1000 - titleIdx;
      } else {
        if (cutoff >= 500) continue;
        contentIdx = item.content.toLowerCase().indexOf(q);
        if (contentIdx === -1) continue;
        score = Math.max(1, 500 - contentIdx);
      }
      if (score <= cutoff) continue;

      var pos = results.length;
      while (pos > 0 && results[pos - 1].score < score) pos--;
      if (results.length === 10) results.pop();
      results.splice(pos, 0, { item: item, score: score, contentIdx: contentIdx });
    }

    if (results.length === 0) {
      resultsEl.innerHTML = '<div class="search-no-results">No results for "' + escapeHtml(query) + '"</div>';
      activeIndex = -1;
      return;
    }

    var escaped = term.replace(/[.*+?^${}()|[\]\\]/g, '\\$&');
    var re = new RegExp('(' + escaped + ')', 'gi');
    var html = '';
    for (var j = 0; j < results.length; j++) {
      var r = results[j].item;
      var idx = results[j].contentIdx;
      if (idx === null) idx = r.content.toLowerCase().indexOf(q);
      var snippet = getSnippet(r.content, term, idx);
      html += '<a class="search-result-item" href="' + r.url + '" data-index="' + j + '">'
        + '<div class="search-result-title">' + highlightMatch(r.title, re) + '</div>'
        + '<div class="search-result-snippet">' + highlightMatch(snippet, re) + '</div>'
        + '</a>';
    }
    html += '<div class="search-hint"><span><kbd>&uarr;</kbd><kbd>&darr;</kbd> navigate</span><span><kbd>Enter</kbd> open</span><span><kbd>ESC</kbd> close</span></div>';
    resultsEl.innerHTML = html;
    activeIndex = -1;
  }

  function updateActive() {
    var items = resultsEl.querySelectorAll('.search-result-item');
    for (var i = 0; i < items.length; i++) {
      items[i].classList.toggle('active', i === activeIndex);
    }
    if (activeIndex >= 0 && items[activeIndex]) {
      items[activeIndex].scrollIntoView({ block: 'nearest' });
    }
  }

  if (input) {
    input.addEventListener('input', function () {
      if (searchData || !input.value.trim()) search(input.value);
      else loadSearchData();
    });

    input.addEventListener('keydown', function (e) {
      var items = resultsEl.querySelectorAll('.search-result-item');
      var count = items.length;
      if (count === 0) return;
      if (e.key === 'ArrowDown') {
        e.preventDefault();
        activeIndex = (activeIndex + 1) % count;
        updateActive();
      } else if (e.key === 'ArrowUp') {
        e.preventDefault();
        activeIndex = (activeIndex - 1 + count) % count;
        updateActive();
      } else if (e.key === 'Enter') {
        e.preventDefault();
        if (activeIndex >= 0 && items[activeIndex]) {
          window.location.href = items[activeIndex].href;
        } else if (items.length > 0) {
          window.location.href = items[0].href;
        }
      }
    });
  }
})();
