  (function() {
    'use strict';

    // Theme managed by shared theme.js (window.ThemeManager namespace)
    // Pull command / registry toggle removed PR1 — handled by <variant-action-bar> component.

    // Variant selection
    // Tracks the most recently requested variant tag, assigned before its update runs;
    // a repeated request for the same tag returns immediately.
    // Guards the init race where container-detail.js (line ~854) and version-tabs.js
    // _dispatchInitialVariant() both trigger selectVariant() for the same default
    // variant on page load.
    var _lastSelectedTag = null;
    function readOptionalArray(raw, attributeName) {
      var result = readVariantSelectionArray(raw);
      if (result.state === 'unreadable') {
        console.warn('Ignoring unusable ' + attributeName + ' attribute');
      }
      return result;
    }

    function selectVariant(el) {
      if (!el) return;
      var _tag = el.dataset.tag || el.dataset.variantTag || '';
      if (_tag && _tag === _lastSelectedTag) return;
      _lastSelectedTag = _tag;

      var section = el.closest('.variants-section');
      if (section) {
        section.querySelectorAll('.variant-tag').forEach(function(t) {
          t.classList.remove('selected');
          // Fix #10: [role="tab"] uses aria-selected (managed by version-tabs.js), not aria-pressed
          if (t.getAttribute('role') !== 'tab') {
            t.setAttribute('aria-pressed', 'false');
          }
        });
      }
      el.classList.add('selected');
      // Fix #10: only set aria-pressed on non-tab elements
      if (el.getAttribute('role') !== 'tab') {
        el.setAttribute('aria-pressed', 'true');
      }

      var tag = el.dataset.tag || '';
      // data-meta="current-tag/size-amd64/size-arm64" elements removed PR1
      // (replaced by variant-action-bar signals strip)

      // Update lineage build_args for selected variant (empty array clears them)
      // Unreadable data-dep-* preserves rendered state, data-variant-deps falls back to the build-argument intersection, and data-build-args only loses that intersection.
      var buildArgs = readOptionalArray(el.dataset.buildArgs, 'data-build-args').array;
      updateLineageBuildArgs(buildArgs);

      // Update dep health section for selected variant
      var argNames = buildArgs.map(function(a) { return a.name; });
      var variantDepsAttr = el.dataset.variantDeps;
      var variantDepsResult = typeof variantDepsAttr === 'undefined'
        ? null
        : readOptionalArray(variantDepsAttr, 'data-variant-deps');
      var variantDepsList = !variantDepsResult || variantDepsResult.state === 'unreadable'
        ? null
        : variantDepsResult.array;
      updateDepHealth(argNames, variantDepsList);

      // Update SBOM sections for selected variant
      updateImageSections(el);

      // Pull command update handled by <variant-action-bar> via phase-b-variant-changed (PR1)

      // Phase B: dispatch event for vanilla custom-element trust strip + Security Scan section
      var variantData = buildPhaseBVariantPayload(el.dataset);
      document.dispatchEvent(new CustomEvent('phase-b-variant-changed', { detail: variantData }));

      // Phase B: postgres variants comparison table follows selected variant's version.
      // Guard on DOM presence — only postgres detail page renders .variants-table-section.
      var variantsSection = document.querySelector('.variants-table-section');
      if (variantsSection) {
        // Variant tag format: "18-vector", "18.2-alpine", "17-base", etc.
        // Extract leading major version digits (terminated by '.', '-', or end-of-string).
        var versionMatch = tag.match(/^(\d+)(?:[.-]|$)/);
        var versionMajor = versionMatch ? versionMatch[1] : null;
        if (versionMajor) {
          var tables = variantsSection.querySelectorAll('.variants-table[data-version]');
          var activeLabel = document.querySelector('[data-field="active-version"]');
          tables.forEach(function(t) {
            // data-version is e.g. "18" or "17" — match by leading digits.
            var tableVerMatch = (t.dataset.version || '').match(/^(\d+)/);
            var tableMajor = tableVerMatch ? tableVerMatch[1] : '';
            var isActive = tableMajor === versionMajor;
            if (isActive) {
              t.setAttribute('data-active', 'true');
              if (activeLabel) activeLabel.textContent = t.dataset.version;
            } else {
              t.removeAttribute('data-active');
            }
          });
        }
      }
    }



    // Create a lineage item DOM element safely (no innerHTML)
    function createLineageItem(name, value, index) {
      var item = document.createElement('div');
      item.className = 'lineage-item';
      item.setAttribute('data-build-arg', name);
      item.style.animationDelay = (index * 0.06) + 's';

      var label = document.createElement('span');
      label.className = 'lineage-label';
      label.textContent = name;

      var val = document.createElement('span');
      val.className = 'lineage-value';
      val.textContent = value;

      item.appendChild(label);
      item.appendChild(val);
      return item;
    }

    // Show the build arguments of the selected image; without any, the block goes away
    function updateLineageBuildArgs(args) {
      var block = document.getElementById('build-arguments');
      var grid = block && block.querySelector('.lineage-grid');
      if (!grid) return;
      block.hidden = args.length === 0;

      // Clear existing build_arg items before rebuilding — idempotent by design.
      // Previously used exit-animation + setTimeout(remove, 250) which caused
      // duplicate items when called twice in rapid succession (double-init race).
      var existingArgs = grid.querySelectorAll('.lineage-item[data-build-arg]');
      existingArgs.forEach(function(item) { item.remove(); });
      args.forEach(function(arg, i) {
        grid.appendChild(createLineageItem(arg.name, arg.value, i));
      });
    }

    // --- Dependency Health: variant-aware filtering ---

    // Get the dep health section's embedded data (parsed once, cached)
    var _depCache = null;
    function getDepData() {
      if (_depCache) return _depCache;
      var section = document.querySelector('.dep-health-section');
      if (!section) return null;
      var updates = readOptionalArray(section.dataset.depUpdates, 'data-dep-updates');
      var allDeps = readOptionalArray(section.dataset.depAll, 'data-dep-all');
      if (updates.state === 'unreadable' || allDeps.state === 'unreadable') return null;
      _depCache = {
        section: section,
        updates: updates.array,
        allDeps: allDeps.array
      };
      return _depCache;
    }

    // Filter dep health section to show only deps relevant to the selected variant
    function updateDepHealth(variantArgNames, variantDepsList) {
      var data = getDepData();
      if (!data) return;

      // If variantDepsList is provided (from data-variant-deps), it is the
      // authoritative list of monitored extension names for this variant.
      // When the list is empty (e.g. postgres base flavor), show a dedicated
      // empty-state message instead of the bar.
      if (variantDepsList !== null && variantDepsList !== undefined) {
        if (variantDepsList.length === 0) {
          // Empty-state: no trackable extensions in this flavor
          var barLabel2 = data.section.querySelector('.dep-bar-label');
          if (barLabel2) {
            var emptyMsg = data.section.querySelector('.dep-monitor-empty');
            if (!emptyMsg) {
              emptyMsg = document.createElement('span');
              emptyMsg.className = 'dep-monitor-empty';
              emptyMsg.textContent = 'No tracked extensions in this flavor';
              barLabel2.parentNode.insertBefore(emptyMsg, barLabel2);
            }
            emptyMsg.style.display = '';
            barLabel2.style.display = 'none';
          }
          // Update badge to reflect no-extension state
          var emptyBadge = data.section.querySelector('.dep-summary-badge');
          if (emptyBadge) {
            emptyBadge.textContent = 'no extensions';
            emptyBadge.className = 'dep-summary-badge dep-badge-neutral';
          }
          // Hide bar and lists — nothing to show
          var barFill2 = data.section.querySelector('.dep-bar-fill');
          var barUnmon2 = data.section.querySelector('.dep-bar-unmonitored');
          if (barFill2) barFill2.style.flex = 0;
          if (barUnmon2) barUnmon2.style.display = 'none';
          var tableWrap2 = data.section.querySelector('.dep-update-table-wrap');
          if (tableWrap2) tableWrap2.style.display = 'none';
          var uptodateDetails2 = data.section.querySelector('.dep-uptodate-details');
          if (uptodateDetails2) uptodateDetails2.style.display = 'none';
          var disabledList2 = data.section.querySelector('.dep-disabled-list');
          if (disabledList2) disabledList2.style.display = 'none';
          return;
        }

        // Non-empty variantDepsList: restore label visibility if previously hidden
        var barLabelRestore = data.section.querySelector('.dep-bar-label');
        var emptyMsgRestore = data.section.querySelector('.dep-monitor-empty');
        if (emptyMsgRestore) emptyMsgRestore.style.display = 'none';
        if (barLabelRestore) barLabelRestore.style.display = '';
      }

      // Build a Set of arg names for this variant.
      // When variantDepsList is provided, use it as the primary filter.
      // Otherwise fall back to the build_args name intersection (legacy path).
      var argSet = {};
      if (variantDepsList !== null && variantDepsList !== undefined) {
        variantDepsList.forEach(function(n) { argSet[n] = true; });
      } else {
        variantArgNames.forEach(function(n) { argSet[n] = true; });
      }

      // Filter deps: monitored deps whose name is in variant's dep list,
      // plus disabled deps whose name is in variant's dep list
      var relevantDeps = data.allDeps.filter(function(d) { return argSet[d.name]; });
      var relevantMonitored = relevantDeps.filter(function(d) { return d.status === 'monitored'; });
      var relevantUpdates = data.updates.filter(function(u) { return argSet[u.name]; });

      // Update summary badge
      var badge = data.section.querySelector('.dep-summary-badge');
      if (badge) {
        if (relevantUpdates.length > 0) {
          badge.className = 'dep-summary-badge dep-badge-warning';
          badge.textContent = relevantUpdates.length + ' update' + (relevantUpdates.length !== 1 ? 's' : '') + ' available';
        } else if (data.section.dataset.depChecked === 'true') {
          // The check ran without error and proposes nothing for this variant
          badge.className = 'dep-summary-badge dep-badge-ok';
          badge.textContent = 'no update proposed';
        } else {
          badge.className = 'dep-summary-badge dep-badge-neutral';
          badge.textContent = relevantMonitored.length + ' monitored';
        }
      }

      // Update progress bar (green = monitored, amber = unmonitored)
      var barLabel = data.section.querySelector('.dep-bar-label');
      var barFill = data.section.querySelector('.dep-bar-fill');
      var barUnmon = data.section.querySelector('.dep-bar-unmonitored');
      var total = relevantDeps.length;
      var monitored = relevantMonitored.length;
      var unmonitored = total - monitored;
      if (barLabel) barLabel.textContent = monitored + '/' + total + ' dependencies monitored';
      if (barFill) barFill.style.flex = (total > 0 ? monitored : 0);
      if (barUnmon) {
        barUnmon.style.flex = unmonitored;
        barUnmon.style.display = unmonitored > 0 ? '' : 'none';
      } else if (unmonitored > 0 && barFill && barFill.parentNode) {
        // Create amber segment if it doesn't exist yet
        var seg = document.createElement('div');
        seg.className = 'dep-bar-unmonitored';
        seg.style.flex = unmonitored;
        barFill.parentNode.appendChild(seg);
      }

      // Filter update table rows
      var tableWrap = data.section.querySelector('.dep-update-table-wrap');
      if (tableWrap) {
        var rows = tableWrap.querySelectorAll('.dep-update-row');
        var visibleCount = 0;
        rows.forEach(function(row) {
          var visible = !!argSet[row.dataset.depName];
          row.style.display = visible ? '' : 'none';
          if (visible) visibleCount++;
        });
        tableWrap.style.display = visibleCount > 0 ? '' : 'none';
      }

      // Filter up-to-date items
      var uptodateDetails = data.section.querySelector('.dep-uptodate-details');
      if (uptodateDetails) {
        var items = uptodateDetails.querySelectorAll('.dep-uptodate-item');
        var uptodateVisible = 0;
        items.forEach(function(item) {
          var name = item.dataset.depName;
          // Visible if in this variant's args AND not in the updates list AND monitored
          var inVariant = !!argSet[name];
          var hasUpdate = relevantUpdates.some(function(u) { return u.name === name; });
          var visible = inVariant && !hasUpdate;
          item.style.display = visible ? '' : 'none';
          if (visible) uptodateVisible++;
        });
        uptodateDetails.style.display = uptodateVisible > 0 ? '' : 'none';
      }

      // Filter disabled/unmonitored items
      var disabledList = data.section.querySelector('.dep-disabled-list');
      if (disabledList) {
        var disabledItems = disabledList.querySelectorAll('.dep-disabled-item');
        var disabledVisible = 0;
        disabledItems.forEach(function(item) {
          var visible = !!argSet[item.dataset.depName];
          item.style.display = visible ? '' : 'none';
          if (visible) disabledVisible++;
        });
        disabledList.style.display = disabledVisible > 0 ? '' : 'none';
      }
    }

    // Count outdated deps for a variant button element
    function countVariantUpdates(variantEl) {
      var data = getDepData();
      if (!data || data.updates.length === 0) return 0;

      // Prefer data-variant-deps (authoritative per-flavor list) over build-args
      var vdAttr = variantEl.dataset.variantDeps;
      var variantDepsResult = typeof vdAttr === 'undefined'
        ? null
        : readOptionalArray(vdAttr, 'data-variant-deps');
      var variantDepsList = !variantDepsResult || variantDepsResult.state === 'unreadable'
        ? null
        : variantDepsResult.array;

      var nameSet = {};
      if (variantDepsList !== null) {
        variantDepsList.forEach(function(n) { nameSet[n] = true; });
      } else {
        var buildArgs = readOptionalArray(variantEl.dataset.buildArgs, 'data-build-args').array;
        buildArgs.forEach(function(a) { nameSet[a.name] = true; });
      }

      return data.updates.filter(function(u) { return nameSet[u.name]; }).length;
    }

    // Add notification badges to variant buttons showing outdated dep count
    function initDepBadges() {
      var data = getDepData();
      if (!data || data.updates.length === 0) return;

      document.querySelectorAll('.variant-tag').forEach(function(tag) {
        var count = countVariantUpdates(tag);
        if (count > 0) {
          var badge = document.createElement('span');
          badge.className = 'variant-dep-badge';
          badge.textContent = count;
          badge.setAttribute('aria-label', count + ' dependency update' + (count !== 1 ? 's' : '') + ' available');
          tag.appendChild(badge);
          tag.classList.add('has-dep-updates');
        }
      });
    }

    // --- SBOM section rendering ---

    // Current SBOM packages data (set when variant is selected)
    var currentSbomPackages = null;

    // Type labels for display
    var sbomTypeLabels = {
      apk: 'Alpine packages',
      golang: 'Go binaries',
      generic: 'Standalone binaries',
      oci: 'Container image',
      pip: 'Python packages',
      npm: 'Node.js packages',
      other: 'Other'
    };

    function setText(id, text) {
      var el = document.getElementById(id);
      if (el) el.textContent = text;
    }

    function formatCount(count, singular, plural) {
      return count + ' ' + (count === 1 ? singular : plural);
    }

    function formatChanges(summary) {
      return '+' + summary.added + ' −' + summary.removed + ' ~' + summary.updated;
    }

    // The value of a data attribute, or null when it is absent or unreadable: unknown.
    function readOptionalJson(raw) {
      if (!raw) return null;
      try { return JSON.parse(raw); } catch(e) { return null; }
    }

    // The packages, the changes and the history of one image. What the page does
    // not know is said to be unknown: it is never shown as zero, nor left from
    // the image that was shown before.
    function updateImageSections(el) {
      updateSbomSection(el);
      updateChangelogSection(el);
      updateHistorySection(el);
    }

    function updateSbomSection(variantEl) {
      var section = document.getElementById('sbom-section');
      if (!section) return;

      var summary = readOptionalJson(variantEl.dataset.sbomSummary);
      var platform = variantEl.dataset.imagePlatform || '';
      var panel = document.getElementById('sbom-package-panel');
      if (panel) { panel.style.display = 'none'; panel.textContent = ''; }
      currentSbomPackages = summary ? readOptionalJson(variantEl.dataset.sbomPackages) : null;

      section.style.display = summary ? '' : 'none';
      var unknown = document.getElementById('sbom-unknown');
      if (unknown) unknown.hidden = !!summary;
      if (!summary) { setText('sbom-summary-metric', 'unknown'); return; }

      var total = formatCount(summary.total, 'package', 'packages');
      setText('sbom-summary-metric', total + ' · ' + platform);
      setText('sbom-total-badge', total);
      setText('sbom-platform', platform);

      var breakdown = document.getElementById('sbom-breakdown');
      if (breakdown) {
        breakdown.textContent = '';
        Object.keys(summary).forEach(function(key) {
          if (key === 'total') return;
          var chip = document.createElement('span');
          chip.className = 'sbom-type-chip';
          if (currentSbomPackages && currentSbomPackages[key]) {
            chip.className += ' sbom-type-chip-clickable';
            chip.setAttribute('role', 'button');
            chip.setAttribute('tabindex', '0');
            chip.setAttribute('aria-expanded', 'false');
            chip.title = 'Click to show ' + (sbomTypeLabels[key] || key) + ' details';
          }
          chip.dataset.type = key;
          chip.textContent = key + ' ';
          var count = document.createElement('span');
          count.className = 'sbom-type-count';
          count.textContent = summary[key];
          chip.appendChild(count);
          breakdown.appendChild(chip);
        });
      }
    }

    function togglePackagePanel(type) {
      var panel = document.getElementById('sbom-package-panel');
      if (!panel || !currentSbomPackages || !currentSbomPackages[type]) return;

      // If already showing this type, collapse
      if (panel.style.display !== 'none' && panel.dataset.activeType === type) {
        panel.style.display = 'none';
        panel.dataset.activeType = '';
        // Update chip aria
        var chips = document.querySelectorAll('.sbom-type-chip-clickable');
        chips.forEach(function(c) { c.setAttribute('aria-expanded', 'false'); c.classList.remove('sbom-type-chip-active'); });
        return;
      }

      var packages = currentSbomPackages[type];
      panel.textContent = '';
      panel.dataset.activeType = type;

      // Header
      var header = document.createElement('div');
      header.className = 'sbom-panel-header';
      var title = document.createElement('span');
      title.className = 'sbom-panel-title';
      title.textContent = (sbomTypeLabels[type] || type) + ' (' + packages.length + ')';
      header.appendChild(title);
      var closeBtn = document.createElement('button');
      closeBtn.className = 'sbom-panel-close';
      closeBtn.textContent = '\u00D7';
      closeBtn.title = 'Close';
      closeBtn.setAttribute('aria-label', 'Close package list');
      closeBtn.onclick = function() { togglePackagePanel(type); };
      header.appendChild(closeBtn);
      panel.appendChild(header);

      // Package grid
      var grid = document.createElement('div');
      grid.className = 'sbom-package-grid';
      packages.forEach(function(pkg) {
        var item = document.createElement('div');
        item.className = 'sbom-package-item';
        var name = document.createElement('span');
        name.className = 'sbom-pkg-name';
        name.textContent = pkg.n;
        name.title = pkg.n;
        item.appendChild(name);
        var ver = document.createElement('span');
        ver.className = 'sbom-pkg-version';
        ver.textContent = pkg.v;
        ver.title = pkg.v;
        item.appendChild(ver);
        grid.appendChild(item);
      });
      panel.appendChild(grid);

      panel.style.display = '';

      // Update chip states
      var chips = document.querySelectorAll('.sbom-type-chip-clickable');
      chips.forEach(function(c) {
        var isActive = c.dataset.type === type;
        c.setAttribute('aria-expanded', isActive ? 'true' : 'false');
        if (isActive) c.classList.add('sbom-type-chip-active');
        else c.classList.remove('sbom-type-chip-active');
      });
    }

    function createFreshnessBadge(change) {
      var freshness = change.freshness || 'not-computed';
      var badge = document.createElement('span');
      var icon = document.createElement('i');
      var label = '';
      badge.className = 'changelog-freshness-badge changelog-freshness-' + freshness;
      icon.setAttribute('aria-hidden', 'true');

      if (freshness === 'up-to-date') {
        icon.className = 'ti ti-circle-check';
        label = 'Latest version is installed';
      } else if (freshness === 'update-available') {
        icon.className = 'ti ti-arrow-up-circle';
        label = change.latest ? ('Update available: latest is ' + change.latest) : 'Update available';
      } else if (freshness === 'query-failed') {
        icon.className = 'ti ti-alert-triangle';
        label = 'Latest version check failed';
      } else {
        return null;
      }

      badge.title = label;
      badge.setAttribute('aria-label', label);
      badge.appendChild(icon);
      return badge;
    }

    function latestLabel(change) {
      if (change.type === 'removed') return '---';
      if (change.latest) return change.latest;
      if (change.freshness === 'query-failed') return 'unknown';
      return '---';
    }

    function updateChangelogSection(variantEl) {
      var section = document.getElementById('changelog-section');
      if (!section) return;

      var changelog = readOptionalJson(variantEl.dataset.changelog);
      var changed = !!changelog && changelog.changes.length > 0;
      section.style.display = changed ? '' : 'none';
      setText('changelog-empty', changed ? '' : (changelog
        ? 'No package changed.'
        : 'The changes since the previous image of this tag are unknown.'));
      setText('changelog-summary-metric', changelog ? formatChanges(changelog.summary) : 'unknown');
      if (!changed) return;
      setText('changelog-summary-badge', formatChanges(changelog.summary));

      var wrap = document.getElementById('changelog-table-wrap');
      if (wrap) {
        wrap.textContent = '';
        var table = document.createElement('table');
        table.className = 'changelog-table';

        var thead = document.createElement('thead');
        var headerRow = document.createElement('tr');
        ['Type', 'Package', 'Previous', 'Current', 'Latest available'].forEach(function(h) {
          var th = document.createElement('th');
          th.textContent = h;
          headerRow.appendChild(th);
        });
        thead.appendChild(headerRow);
        table.appendChild(thead);

        var tbody = document.createElement('tbody');
        var shownChanges = changelog.changes.slice(0, 50);
        shownChanges.forEach(function(change, i) {
          var tr = document.createElement('tr');
          tr.style.animationDelay = (i * 0.04) + 's';

          var tdType = document.createElement('td');
          var typeBadge = document.createElement('span');
          typeBadge.className = 'changelog-type-badge changelog-type-' + change.type;
          typeBadge.textContent = change.type;
          tdType.appendChild(typeBadge);
          tr.appendChild(tdType);

          var tdName = document.createElement('td');
          tdName.className = 'changelog-pkg-name';
          tdName.textContent = change.name;
          tr.appendChild(tdName);

          var tdFrom = document.createElement('td');
          tdFrom.className = 'changelog-version';
          tdFrom.textContent = change.from || change.version || '---';
          tr.appendChild(tdFrom);

          var tdTo = document.createElement('td');
          tdTo.className = 'changelog-version changelog-version-new';
          var currentVersion = document.createElement('span');
          currentVersion.textContent = change.to || (change.type === 'added' ? change.version : '---');
          tdTo.appendChild(currentVersion);
          var freshnessBadge = createFreshnessBadge(change);
          if (freshnessBadge) tdTo.appendChild(freshnessBadge);
          tr.appendChild(tdTo);

          var tdLatest = document.createElement('td');
          tdLatest.className = 'changelog-version changelog-version-latest';
          tdLatest.textContent = latestLabel(change);
          if (change.freshness === 'query-failed') tdLatest.title = 'query failed';
          tr.appendChild(tdLatest);

          tbody.appendChild(tr);
        });
        var hiddenChanges = changelog.changes.length - shownChanges.length;
        if (hiddenChanges > 0) {
          var trMore = document.createElement('tr');
          var tdMore = document.createElement('td');
          tdMore.colSpan = 5;
          tdMore.textContent = hiddenChanges + ' more ' + (hiddenChanges === 1 ? 'change' : 'changes') + ' not shown';
          trMore.appendChild(tdMore);
          tbody.appendChild(trMore);
        }
        table.appendChild(tbody);
        wrap.appendChild(table);
      }
    }

    var _historyChart = null;

    function renderHistoryChart(history, variantTag) {
      var chartWrap = document.getElementById('history-chart-wrap');
      var canvas = document.getElementById('history-trend-chart');
      if (!chartWrap || !canvas || typeof Chart === 'undefined') return;
      if (history.length < 2) { chartWrap.style.display = 'none'; return; }

      // Destroy previous chart instance
      if (_historyChart) { _historyChart.destroy(); _historyChart = null; }

      // Reverse for chronological order (oldest first)
      var sorted = history.slice().reverse();
      var labels = sorted.map(function(b) {
        var d = new Date(b.created || '');
        return isNaN(d.getTime()) ? '?' : d.toISOString().slice(5, 10);
      });
      // An unknown number leaves a gap in the line; zero is a number
      var pkgData = sorted.map(function(b) { return b.packages; });

      var isDark = document.documentElement.getAttribute('data-theme') !== 'light';
      var gridColor = isDark ? 'rgba(255,255,255,0.06)' : 'rgba(0,0,0,0.06)';
      var textColor = isDark ? 'rgba(255,255,255,0.5)' : 'rgba(0,0,0,0.5)';

      var datasets = [{
        label: 'Packages',
        data: pkgData,
        borderColor: '#6366f1',
        backgroundColor: 'rgba(99,102,241,0.1)',
        fill: true,
        tension: 0.3,
        yAxisID: 'y',
        pointRadius: 3,
        pointHoverRadius: 5
      }];

      var scales = {
        x: { grid: { color: gridColor }, ticks: { color: textColor, font: { size: 10 } } },
        y: {
          position: 'left',
          title: { display: true, text: 'Packages', color: textColor, font: { size: 10 } },
          grid: { color: gridColor },
          ticks: { color: textColor, font: { size: 10 } }
        }
      };
      chartWrap.style.display = '';
      _historyChart = new Chart(canvas, {
        type: 'line',
        data: { labels: labels, datasets: datasets },
        options: {
          responsive: true,
          maintainAspectRatio: false,
          interaction: { mode: 'index', intersect: false },
          plugins: {
            title: variantTag ? {
              display: true,
              text: 'Build history — ' + variantTag,
              color: textColor,
              font: { size: 12, weight: '500' },
              align: 'start',
              padding: { bottom: 8 }
            } : { display: false },
            legend: { labels: { color: textColor, font: { size: 11 }, usePointStyle: true, pointStyle: 'circle' } }
          },
          scales: scales
        }
      });
    }

    function updateHistorySection(variantEl) {
      var section = document.getElementById('history-section');
      if (!section) return;

      var history = readOptionalJson(variantEl.dataset.buildHistory);
      if (!Array.isArray(history) || history.length === 0) {
        section.style.display = 'none';
        setText('history-summary-metric', 'unknown');
        return;
      }

      section.style.display = '';
      setText('history-summary-metric', formatCount(history.length, 'image', 'images'));

      // Render trend chart — title shows "container:tag" so the user always
      // knows which variant the chart reflects (default landing page may be
      // a flavor without extensions data, hence the explicit identifier).
      var rawTag = (variantEl && variantEl.dataset && variantEl.dataset.tag) || '';
      var vab = document.querySelector('variant-action-bar');
      var containerName = (vab && vab.dataset && vab.dataset.container) || '';
      var variantTag = rawTag ? (containerName ? containerName + ':' + rawTag : rawTag) : '';
      renderHistoryChart(history, variantTag);

      // Render table
      var wrap = document.getElementById('history-table-wrap');
      if (wrap) {
        wrap.textContent = '';
        var table = document.createElement('table');
        table.className = 'history-table';

        var headers = ['Date', 'Image', 'Packages', 'Changes'];

        var thead = document.createElement('thead');
        var headerRow = document.createElement('tr');
        headers.forEach(function(h) {
          var th = document.createElement('th');
          th.textContent = h;
          headerRow.appendChild(th);
        });
        thead.appendChild(headerRow);
        table.appendChild(thead);

        var tbody = document.createElement('tbody');
        history.forEach(function(build, i) {
          var tr = document.createElement('tr');
          tr.style.animationDelay = (i * 0.04) + 's';

          var tdDate = document.createElement('td');
          tdDate.className = 'history-date';
          var d = new Date(build.created || '');
          tdDate.textContent = isNaN(d.getTime()) ? 'unknown' : d.toISOString().slice(0, 10);
          tr.appendChild(tdDate);

          var tdImage = document.createElement('td');
          tdImage.className = 'history-version';
          tdImage.textContent = build.digest.slice(0, 19);
          tdImage.title = build.digest;
          tr.appendChild(tdImage);

          var tdPkgs = document.createElement('td');
          tdPkgs.textContent = typeof build.packages === 'number' ? build.packages : 'unknown';
          tr.appendChild(tdPkgs);

          var tdChanges = document.createElement('td');
          tdChanges.className = 'history-changes';
          tdChanges.textContent = build.changes ? formatChanges(build.changes) : 'unknown';
          tr.appendChild(tdChanges);

          tbody.appendChild(tr);
        });
        table.appendChild(tbody);
        wrap.appendChild(table);
      }
    }

    // Fix #2: update Provenance section on variant change (show/hide per-variant blocks)
    document.addEventListener('phase-b-variant-changed', function(e) {
      var tag = e.detail && e.detail.tag ? e.detail.tag : '';
      // Show the matching provenance section; hide all others
      var provSections = document.querySelectorAll('.provenance[data-variant-tag]');
      if (provSections.length > 0) {
        provSections.forEach(function(s) {
          s.style.display = s.dataset.variantTag === tag ? '' : 'none';
        });
      }
    });

    // Update security-scan-card chrome (header h3 + card visibility) on variant change.
    document.addEventListener('phase-b-variant-changed', function(e) {
      var detail = e.detail;
      if (!detail) return;
      var card = document.querySelector('.security-scan-card');
      if (!card) return;
      var summary = detail.trivy_summary;
      var header = card.querySelector('.security-scan-card-header h3');
      if (detail.trivy_summary_state === 'unreadable') {
        card.style.display = '';
        if (header) {
          header.textContent = 'Security evidence could not be read for image ' + (detail.tag || 'this image');
        }
        return;
      }
      if (!summary || !summary.display_source) {
        card.style.display = '';
        if (header) {
          header.textContent = 'Security evidence is not recorded for image ' + (detail.tag || 'this image');
        }
        return;
      }
      card.style.display = '';
      if (!header) return;
      var dateStr = (summary.as_of || '').slice(0, 10);
      var imageTag = detail.tag || 'this image';
      if (summary.display_source === 'code-scanning') {
        header.textContent = 'Trivy · Code Scanning for image ' + imageTag + ' fetched ' + dateStr;
      } else if (summary.display_source === 'scan-record') {
        header.textContent = 'Trivy · recorded scan for image ' + imageTag + ' ' + dateStr;
      } else if (summary.display_source === 'unavailable') {
        header.textContent = 'Security evidence unavailable for image ' + imageTag;
      } else {
        header.textContent = 'Security evidence is not recorded for image ' + (detail.tag || 'this image');
      }
    });

    // <version-tabs> emits 'version-tabs-changed' when user activates a tab.
    // selectVariant() reads all data-* from the activated <button.variant-tag>
    // and dispatches `phase-b-variant-changed` for <trust-strip>/<security-scan>.
    document.addEventListener('version-tabs-changed', function(e) {
      // Find the activated button by tag value — it carries all data-* the page needs
      var activatedTab = document.querySelector(
        '.variant-tag[data-tag="' + (e.detail && e.detail.tag ? e.detail.tag : '') + '"]'
      );
      if (activatedTab) selectVariant(activatedTab);
    });

    // Event delegation
    document.addEventListener('click', function(e) {
      // M-N2: fallback — if version-tabs.js failed to register the custom element,
      // we still handle tab clicks here so variant switching remains operative.
      // If <version-tabs> is registered AND the click is inside it, defer to
      // the 'version-tabs-changed' listener above (which calls selectVariant).
      var tag = e.target.closest('.variant-tag');
      if (tag) {
        var insideVersionTabs = e.target.closest('version-tabs');
        var versionTabsDefined = typeof customElements !== 'undefined' &&
                                 customElements.get('version-tabs');
        if (!insideVersionTabs || !versionTabsDefined) {
          selectVariant(tag);
        }
      }

      var chip = e.target.closest('.sbom-type-chip-clickable');
      if (chip) togglePackagePanel(chip.dataset.type);

      // .detail-registry-btn / #detail-copy-btn handlers removed PR1 — handled by <variant-action-bar>

      // Provenance section copy buttons — emit class is .provenance-copy-btn
      // (renamed from .copy-btn to avoid colliding with dashboard.css's
      // pull-command .copy-btn rule when both stylesheets share a layout).
      var copyBtn = e.target.closest('.provenance-copy-btn[data-copy]');
      if (copyBtn) {
        var textToCopy = copyBtn.dataset.copy || '';
        var liveRegion = document.getElementById('status-live');
        function showProvCopied() {
          // M-N8: do NOT use aria-pressed on one-shot copy actions (aria-pressed is for
          // toggle buttons only). The live region provides the announcement instead.
          copyBtn.textContent = '✓';
          copyBtn.setAttribute('aria-label', 'Copied');
          if (liveRegion) liveRegion.textContent = 'Copied';
          setTimeout(function () {
            copyBtn.textContent = '⧉';
            copyBtn.setAttribute('aria-label', copyBtn.dataset.ariaLabel || 'Copy to clipboard');
            if (liveRegion) liveRegion.textContent = '';
          }, 2000);
        }
        navigator.clipboard.writeText(textToCopy).then(showProvCopied).catch(function () {
          // Fallback for Safari/older browsers
          var ta = document.createElement('textarea');
          ta.value = textToCopy;
          ta.style.position = 'fixed';
          ta.style.opacity = '0';
          document.body.appendChild(ta);
          ta.select();
          document.execCommand('copy');
          document.body.removeChild(ta);
          showProvCopied();
        });
      }

      if (e.target.closest('.theme-toggle')) {
        ThemeManager.toggleTheme();
      }
    });

    document.addEventListener('keydown', function(e) {
      if (e.key === 'Enter' || e.key === ' ') {
        var chip = e.target.closest('.sbom-type-chip-clickable');
        if (chip) { e.preventDefault(); togglePackagePanel(chip.dataset.type); return; }
        // Skip .variant-tag keydown inside <version-tabs> — handled by version-tabs.js
        var tag = e.target.closest('.variant-tag');
        if (tag && !e.target.closest('version-tabs')) { e.preventDefault(); selectVariant(tag); }
      }
    });

    // Initialize: dep badges on variant buttons, then auto-select default variant
    initDepBadges();
    var defaultVariant = document.querySelector('.variant-tag.selected');
    if (defaultVariant) {
      selectVariant(defaultVariant);
    } else {
      // A container without variants: one image, on a hidden element
      var carrier = document.getElementById('image-data-carrier');
      if (carrier) updateImageSections(carrier);
    }

    // Registry toggle + pull input init removed PR1 — handled by <variant-action-bar>
  })();
