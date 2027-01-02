#!/usr/bin/env bats

load "../fixtures/site-services/site"

# Unit tests for dashboard helper functions in generate-dashboard.sh
# Covers the vulnerability summaries and the action bar

setup() {
    TEST_DIR=$(mktemp -d)
    ORIG_DIR="$PWD"
    cd "$TEST_DIR" || exit 1

    # Source generate-dashboard.sh — the BASH_SOURCE guard prevents
    # generate_data from running when sourced, only functions are defined
    source "$ORIG_DIR/helpers/logging.sh" 2>/dev/null || true
    source "$ORIG_DIR/helpers/variant-utils.sh" 2>/dev/null || true
    source "$ORIG_DIR/helpers/published-image.sh"
    source "$ORIG_DIR/generate-dashboard.sh" 2>/dev/null || true
    source "$ORIG_DIR/helpers/trivy-utils.sh" 2>/dev/null || true

    # Override SCRIPT_DIR AFTER sourcing — generate-dashboard.sh line 11
    # sets it to dirname "$0", we need it pointing to our test dir
    export SCRIPT_DIR="$TEST_DIR"
}

teardown() {
    cd "$ORIG_DIR" || true
    rm -rf "$TEST_DIR"
}

@test "caller-provided Trivy cache survives the dashboard-profiling suite" {
    local caller_cache="$TEST_DIR/caller-provided-trivy-cache"
    printf 'caller-owned\n' > "$caller_cache"

    run bash -c 'cd "$1" && TRIVY_CACHE_FILE="$2" bats "$3"' _ \
        "$ORIG_DIR" "$caller_cache" "$ORIG_DIR/tests/unit/dashboard-profiling.bats"
    [ "$status" -eq 0 ] || {
        echo "$output" >&2
        return 1
    }
    [ -f "$caller_cache" ]
}

# ===================================================================
# Non-variant vulnerability summary
# Integration-style: calls generate_data() with mocked helpers so the
# non-variant (has_variants:false) code path is exercised end-to-end.
# ===================================================================

@test "generate_data: non-variant container emits only a well-formed trivy_summary" {
    # ---- fixture: minimal container directory (no variants.yaml) ----
    mkdir -p "$TEST_DIR/myapp"
    printf '#!/bin/bash\necho "1.2.3"\n' > "$TEST_DIR/myapp/version.sh"
    chmod +x "$TEST_DIR/myapp/version.sh"
    printf 'FROM alpine:3.19\n' > "$TEST_DIR/myapp/Dockerfile"

    # Output dirs expected by generate_data
    mkdir -p "$TEST_DIR/docs/site/_data"
    mkdir -p "$TEST_DIR/docs/site/_containers"

    # Point generate-dashboard.sh globals at TEST_DIR
    export SCRIPT_DIR="$TEST_DIR"
    DATA_FILE="$TEST_DIR/docs/site/_data/containers.yml"
    CONTAINERS_DIR="$TEST_DIR/docs/site/_containers"
    STATS_FILE="$TEST_DIR/docs/site/_data/stats.yml"
    TRIVY_CACHE_FILE=$(mktemp)
    export TRIVY_CACHE_FILE DATA_FILE CONTAINERS_DIR STATS_FILE

    # ---- mock all external helpers ----
    get_current_published_version() { echo "1.2.3"; }
    get_container_build_status()     { echo "success"; }
    populate_container_build_status_cache() { :; }
    get_dockerhub_stats()            { echo "pulls:0 stars:0"; }
    mock_published_images
    build_trivy_category()           { echo "myapp:1.2.3"; }
    TEST_NONVARIANT_TRIVY_SUMMARY='{"display_source":"unavailable","last_scan":null,"as_of":null,"counts":{"critical":0,"high":0,"medium":0,"low":0,"info":0},"top_advisories":[],"scan_record":null,"code_scanning":null}'
    get_trivy_summary() {
        [[ "${TEST_NONVARIANT_TRIVY_FAILURE:-false}" == "true" ]] && return 1
        printf '%s\n' "$TEST_NONVARIANT_TRIVY_SUMMARY"
    }
    generate_container_page()        { :; }
    fetch_recent_activity()          { echo "[]"; }
    calculate_build_success_rate()   { echo "5:5:100"; }
    write_stats_file()               { :; }
    export -f get_current_published_version get_container_build_status \
              populate_container_build_status_cache get_dockerhub_stats \
              build_trivy_category \
              get_trivy_summary generate_container_page fetch_recent_activity \
              calculate_build_success_rate write_stats_file

    # ---- run generate_data (not via `run` — we need side-effects on disk) ----
    generate_data

    # ---- assert: containers.yml contains trivy_summary ----
    [ -f "$DATA_FILE" ]
    yml_content=$(cat "$DATA_FILE")
    [[ "$yml_content" == *"trivy_summary"* ]]
    [[ "$yml_content" == *"display_source: unavailable"* ]]
    # Validate production schema: counts sub-object must be present (not flat critical/high at top level).
    # yq -P serialises {"counts":{"critical":0,...}} as "counts:\n  critical: 0" in YAML.
    [[ "$yml_content" == *"counts:"* ]]

    # An invalid helper object is an internal invariant failure, not ordinary
    # absence: publish the explicit unavailable state and make it observable.
    TEST_NONVARIANT_TRIVY_SUMMARY='{"display_source":"scan-record","last_scan":"2026-09-04T00:00:00Z","as_of":"2026-09-04T00:00:00Z","counts":{"critical":0,"high":0,"medium":0,"low":0,"info":0},"top_advisories":[],"scan_record":{"scan_at":"2026-09-04T00:00:00Z","counts":{"critical":0,"high":0,"medium":0,"low":0,"info":0}},"code_scanning":{"fetched_at":"2026-09-05T00:00:00Z","counts":{"critical":0,"high":1,"medium":0,"low":0,"info":0},"top_advisories":[]}}'
    run generate_data
    [ "$status" -eq 0 ]
    [[ "$output" == *"invalid helper result"* ]]
    [[ "$output" == *"myapp:1.2.3"* ]]
    run yq -e '.[0].trivy_summary.display_source == "unavailable"' "$DATA_FILE"
    [ "$status" -eq 0 ]

    # A helper failure receives the same treatment rather than the historical
    # empty-object substitution that omitted trivy_summary altogether.
    TEST_NONVARIANT_TRIVY_FAILURE=true
    run generate_data
    [ "$status" -eq 0 ]
    [[ "$output" == *"get_trivy_summary failed"* ]]
    [[ "$output" == *"myapp:1.2.3"* ]]
    run yq -e '.[0].trivy_summary.display_source == "unavailable"' "$DATA_FILE"
    [ "$status" -eq 0 ]

    rm -f "$TRIVY_CACHE_FILE"
}

# ===================================================================
# Variant Trivy-summary emission
# ===================================================================

_collect_variant_yaml_with_trivy_summary() {
    variant_image_tag() { printf '%s-%s\n' "$1" "$2"; }
    variant_property() {
        case "$3" in
            description) printf 'Base variant\n' ;;
            default) printf 'true\n' ;;
            *) printf '\n' ;;
        esac
    }
    get_variant_build_args_json() { printf '[]\n'; }
    build_trivy_category() { printf 'variant:1.0-base\n'; }
    PUBLISHED_DIR="$TEST_DIR/published"
    get_trivy_summary() {
        [[ "${TEST_VARIANT_TRIVY_FAILURE:-false}" == "true" ]] && return 1
        printf '%s\n' "$TEST_TRIVY_SUMMARY"
    }
    variant_deps_for_flavor() { printf '[]\n'; }

    collect_variant_json "variant" "$TEST_DIR/variant" "base" "1.0" false 2>/dev/null | yq -P
}

# ===================================================================
# Variant action bar default publication observation
# The observation of the current version must reach both the rendered no-script
# fallback and the component, as a default for a row that has none of its own.
# ===================================================================

@test "variant action bar renders the versions-only default command in no-script and interactive paths" {
    run node - "$ORIG_DIR/docs/site/_includes/variant-action-bar.html" "$ORIG_DIR/docs/site/assets/js/components/variant-action-bar.js" <<'NODE'
const fs = require('fs');
const vm = require('vm');
const [templatePath, componentPath] = process.argv.slice(2);
const tag = '1.2.3';
const observation = {
  registry: 'ghcr.io', repository: 'oorabona/fixture', tag,
  source: 'registry_manifest_lookup',
  index_digest: 'sha256:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa'
};

function escapeAttribute(value) {
  return value.replace(/&/g, '&amp;').replace(/"/g, '&quot;')
    .replace(/</g, '&lt;').replace(/>/g, '&gt;');
}

function renderVersionsOnlyActionBar() {
  const source = fs.readFileSync(templatePath, 'utf8');
  const expectedAttribute = 'data-default-publication-observation="{{ _vab_default_publication_observation | jsonify | escape }}"';
  const startTag = source.match(/<variant-action-bar\s+id="variant-action-bar"[\s\S]*?>/);
  if (!startTag || !startTag[0].includes(expectedAttribute)) throw new Error('default observation is not serialized');
  const renderedStartTag = startTag[0].replace(
    expectedAttribute,
    'data-default-publication-observation="' + escapeAttribute(JSON.stringify(observation)) + '"'
  );
  const noScriptStart = source.indexOf('<noscript>');
  const variantDetails = source.indexOf('{%- if page.versions or page.variants -%}', noScriptStart);
  let noScript = source.slice(noScriptStart, variantDetails);
  noScript = noScript.replace(
    /\{%- if _vab_default_has_publication_observation -%\}([\s\S]*?)\{%- else -%\}([\s\S]*?)\{%- endif -%\}/,
    '$1'
  );
  noScript = noScript.replace(/\{\{ page\.github_username \| escape \}\}/g, 'oorabona')
    .replace(/\{\{ page\.name \| escape \}\}/g, 'fixture')
    .replace(/\{\{ _vab_default_tag \| escape \}\}/g, tag);
  return { renderedStartTag, noScript };
}

function loadBar() {
  global.HTMLElement = class {};
  const definitions = {};
  global.customElements = { get: () => undefined, define: (name, value) => { definitions[name] = value; } };
  const modelPath = componentPath.replace('/components/variant-action-bar.js', '/variant-selection-model.js');
  vm.runInThisContext(fs.readFileSync(modelPath, 'utf8'), { filename: modelPath });
  vm.runInThisContext(fs.readFileSync(componentPath, 'utf8'), { filename: componentPath });
  return new definitions['variant-action-bar']();
}

function interactivePull(defaultObservation) {
  const bar = loadBar();
  bar.dataset = {
    container: 'fixture', imageBase: 'ghcr.io/oorabona/fixture', defaultTag: tag,
    defaultVersion: '', defaultFlavor: '', registries: '[{"id":"ghcr","label":"GHCR"}]',
    versions: '[{"tag":"1.2.3","variants":[]}]', flavors: '[]', variants: '[]',
    defaultPublicationObservation: JSON.stringify(defaultObservation)
  };
  bar._parseData();
  const pull = { textContent: '' };
  bar.querySelectorAll = () => [];
  bar.querySelector = (selector) => selector === '[data-vab-cmd="pull"]' ? pull : null;
  bar._updateCollapsedActionsState = () => {};
  bar._updateStickyCommand = () => {};
  bar._updateCommands();
  return pull.textContent;
}

const rendered = renderVersionsOnlyActionBar();
const expected = 'docker pull ghcr.io/oorabona/fixture:' + tag;
if (!rendered.renderedStartTag.includes('data-default-publication-observation="' + escapeAttribute(JSON.stringify(observation)) + '"')) process.exit(1);
if (!rendered.noScript.includes(expected)) process.exit(1);
if (interactivePull(observation) !== expected) process.exit(1);
NODE
    [ "$status" -eq 0 ] || { echo "$output" >&2; return 1; }
}

@test "variant action bar rejects default observations whose tag or repository disagrees with the rendered reference" {
    run node - "$ORIG_DIR/docs/site/assets/js/components/variant-action-bar.js" <<'NODE'
const fs = require('fs');
const vm = require('vm');
global.HTMLElement = class {};
const definitions = {};
global.customElements = { get: () => undefined, define: (name, value) => { definitions[name] = value; } };
const modelPath = process.argv[2].replace('/components/variant-action-bar.js', '/variant-selection-model.js');
vm.runInThisContext(fs.readFileSync(modelPath, 'utf8'), { filename: modelPath });
vm.runInThisContext(fs.readFileSync(process.argv[2], 'utf8'), { filename: process.argv[2] });
const bar = new definitions['variant-action-bar']();
bar.dataset = {
  container: 'fixture', imageBase: 'ghcr.io/oorabona/fixture', defaultTag: '1.2.3',
  defaultVersion: '', defaultFlavor: '', registries: '[{"id":"ghcr","label":"GHCR"}]',
  versions: '[{"tag":"1.2.3","variants":[]}]', flavors: '[]', variants: '[]',
  defaultPublicationObservation: JSON.stringify({
    registry: 'ghcr.io', repository: 'oorabona/fixture', tag: 'other-tag', source: 'registry_tag_lookup'
  })
};
bar._parseData();
const pull = { textContent: '' };
bar.querySelectorAll = () => [];
bar.querySelector = (selector) => selector === '[data-vab-cmd="pull"]' ? pull : null;
bar._updateCommands();
if (pull.textContent || bar._hasPublicationObservation(bar._currentVariant, '1.2.3')) process.exit(1);
bar.dataset.defaultPublicationObservation = JSON.stringify({
  registry: 'ghcr.io', repository: 'oorabona/other-fixture', tag: '1.2.3', source: 'registry_tag_lookup'
});
bar._parseData();
if (bar._hasPublicationObservation(bar._currentVariant, '1.2.3')) process.exit(1);
NODE
    [ "$status" -eq 0 ] || { echo "$output" >&2; return 1; }
}

@test "variant action bar rejects malformed, absent, and invalid-JSON default observations without throwing" {
    run node - "$ORIG_DIR/docs/site/assets/js/components/variant-action-bar.js" <<'NODE'
const fs = require('fs');
const vm = require('vm');
global.HTMLElement = class {};
const definitions = {};
global.customElements = { get: () => undefined, define: (name, value) => { definitions[name] = value; } };
const modelPath = process.argv[2].replace('/components/variant-action-bar.js', '/variant-selection-model.js');
vm.runInThisContext(fs.readFileSync(modelPath, 'utf8'), { filename: modelPath });
vm.runInThisContext(fs.readFileSync(process.argv[2], 'utf8'), { filename: process.argv[2] });
function hasObservation(value, includeAttribute) {
  const bar = new definitions['variant-action-bar']();
  bar.dataset = {
    container: 'fixture', imageBase: 'ghcr.io/oorabona/fixture', defaultTag: '1.2.3',
    defaultVersion: '', defaultFlavor: '', registries: '[{"id":"ghcr","label":"GHCR"}]',
    versions: '[{"tag":"1.2.3","variants":[]}]', flavors: '[]', variants: '[]'
  };
  if (includeAttribute) bar.dataset.defaultPublicationObservation = value;
  bar._parseData();
  return bar._hasPublicationObservation(bar._currentVariant, '1.2.3');
}
const malformed = JSON.stringify({
  registry: 'ghcr.io', repository: 'oorabona/fixture', tag: '1.2.3',
  source: 'registry_manifest_lookup', index_digest: 'sha256:not-a-manifest'
});
if (hasObservation(malformed, true) || hasObservation('', false) || hasObservation('{not-json', true)) process.exit(1);
NODE
    [ "$status" -eq 0 ] || { echo "$output" >&2; return 1; }
}

@test "variant action bar fills an absent current observation from an exact default without overriding its own observation" {
    run node - "$ORIG_DIR/docs/site/assets/js/components/variant-action-bar.js" <<'NODE'
const fs = require('fs');
const vm = require('vm');
global.HTMLElement = class {};
const definitions = {};
global.customElements = { get: () => undefined, define: (name, value) => { definitions[name] = value; } };
const modelPath = process.argv[2].replace('/components/variant-action-bar.js', '/variant-selection-model.js');
vm.runInThisContext(fs.readFileSync(modelPath, 'utf8'), { filename: modelPath });
vm.runInThisContext(fs.readFileSync(process.argv[2], 'utf8'), { filename: process.argv[2] });
const tag = '1.2.3-base';
function isOffered(variantObservation, defaultObservation) {
  const bar = new definitions['variant-action-bar']();
  bar.dataset = {
    container: 'fixture', imageBase: 'ghcr.io/oorabona/fixture', defaultTag: tag,
    defaultVersion: '1.2.3', defaultFlavor: 'base', registries: '[{"id":"ghcr","label":"GHCR"}]',
    versions: '[{"tag":"1.2.3","variants":[{"tag":"1.2.3-base"}]}]', flavors: '[]',
    variants: JSON.stringify([{ tag, version: '1.2.3', flavor: 'base', publication_observation: variantObservation }]),
    defaultPublicationObservation: JSON.stringify(defaultObservation)
  };
  bar._parseData();
  return bar._hasPublicationObservation(bar._currentVariant, tag);
}
const valid = { registry: 'ghcr.io', repository: 'oorabona/fixture', tag, source: 'registry_tag_lookup' };
const otherTag = { registry: 'ghcr.io', repository: 'oorabona/fixture', tag: 'other-tag', source: 'registry_tag_lookup' };
const otherRepository = { registry: 'ghcr.io', repository: 'oorabona/other-fixture', tag, source: 'registry_tag_lookup' };
if (!isOffered(undefined, valid)) process.exit(1);
if (isOffered(undefined, otherTag) || isOffered(undefined, otherRepository)) process.exit(1);
if (isOffered(otherTag, valid)) process.exit(1);
if (!isOffered(valid, otherTag)) process.exit(1);
NODE
    [ "$status" -eq 0 ] || { echo "$output" >&2; return 1; }
}

@test "the action bar gives the command of the chosen image, and none for an image without signature" {
    run node - "$ORIG_DIR/docs/site/assets/js/components/variant-action-bar.js" <<'NODE'
const fs = require('fs');
const vm = require('vm');
const assert = require('assert');
// A component hears its own events; the document hears those that bubble.
const listeners = {};
global.HTMLElement = class {
  addEventListener(type, listener) { (this.heard ||= {})[type] = listener; }
  dispatchEvent(event) {
    this.heard?.[event.type]?.(event);
    if (event.bubbles) document.dispatchEvent(event);
  }
  contains() { return true; }
  click(selector, element) { this.heard.click({ target: { closest: (asked) => asked === selector ? element : null } }); }
};
const definitions = {};
global.customElements = { get: () => undefined, define: (name, value) => { definitions[name] = value; } };
global.window = global;
global.isSecureContext = true;
global.CustomEvent = class {
  constructor(type, options) { this.type = type; this.detail = options.detail; this.bubbles = options.bubbles === true; }
};
global.document = {
  addEventListener: (type, listener) => { (listeners[type] ||= []).push(listener); },
  dispatchEvent: (event) => (listeners[event.type] || []).forEach((listener) => listener(event)),
  body: { dispatchEvent: (event) => { if (event.bubbles) document.dispatchEvent(event); } }
};
let copied;
Object.defineProperty(global, 'navigator', { configurable: true,
  value: { clipboard: { writeText: (value) => { copied = value; return new Promise(() => {}); } } } });
for (const path of ['/variant-selection-model.js', '/phase-b-variant-payload.js', '/components/variant-action-bar.js', '/components/version-tabs.js']) {
  const file = process.argv[2].replace('/components/variant-action-bar.js', path);
  vm.runInThisContext(fs.readFileSync(file, 'utf8'), { filename: file });
}
const commands = {
  '1-signed': 'gh attestation verify oci://ghcr.io/o/app@sha256:aaa --repo o/r --predicate-type https://spdx.dev/Document/v2.3',
  '1-plain': '',
  '1-other': 'gh attestation verify oci://ghcr.io/o/app@sha256:bbb --repo o/r --predicate-type https://spdx.dev/Document/v2.3'
};
// The sizes for amd64 and arm64; the last image has one platform.
const sizes = { '1-signed': ['3.0MB', '2.5MB'], '1-plain': ['4.0MB', '3.5MB'], '1-other': ['5.0MB', ''] };
const variants = Object.keys(commands).map((tag) => ({
  tag, version: '1', flavor: tag.slice(2), published: true, verify_command: commands[tag],
  size_amd64: sizes[tag][0], size_arm64: sizes[tag][1],
  publication_observation: { registry: 'ghcr.io', repository: 'o/app', tag, source: 'registry_tag_lookup' }
}));
const bar = new definitions['variant-action-bar']();
bar.dataset = {
  container: 'app', imageBase: 'ghcr.io/o/app', defaultTag: '1-signed', defaultVersion: '1', defaultFlavor: 'signed',
  registries: '[{"id":"ghcr","label":"GHCR"}]', versions: '[{"tag":"1","variants":[]}]', flavors: '[]',
  variants: JSON.stringify(variants)
};
bar._parseData();
function commandBlock(name) {
  const code = { textContent: '', closest: () => null };
  const copy = { dataset: {}, getAttribute: () => name, querySelector: () => null };
  return { code, copy, hidden: false,
    querySelector(selector) { return selector === '[data-vab-cmd="' + name + '"]' ? code : null; } };
}
const blocks = { pull: commandBlock('pull'), verify: commandBlock('verify') };
bar.querySelectorAll = (selector) => selector.includes('command') || selector.includes('cmd-block')
  ? [blocks.pull, blocks.verify] : [];
const shownSizes = { 'size-amd64': { textContent: '' }, 'size-arm64': { textContent: '' } };
bar.querySelector = (selector) => {
  const match = selector.match(/data-vab-(cmd|copy)="(pull|verify)"/);
  const size = selector.match(/data-vab-signal="(size-\w+)"/);
  if (size) return shownSizes[size[1]];
  return match ? blocks[match[2]][match[1] === 'cmd' ? 'code' : 'copy'] : null;
};
bar._updateCollapsedActionsState = () => {};
bar._updateStickyCommand = () => {};
bar._attachListeners();
// The list of versions of the page
const versions = Object.keys(commands).map((tag) => ({
  dataset: { tag }, classList: { toggle() {} }, focus() {}, setAttribute() {}, getAttribute: () => null }));
const tabs = new definitions['version-tabs']();
tabs.querySelectorAll = () => versions;
tabs.connectedCallback();
function expectImage(tag) {
  assert.deepStrictEqual([shownSizes['size-amd64'].textContent, shownSizes['size-arm64'].textContent],
    { '1-signed': ['3.0MB', '2.5MB'], '1-plain': ['4.0MB', '3.5MB'], '1-other': ['5.0MB', '—'] }[tag], tag);
  assert.strictEqual(blocks.pull.hidden, false, tag);
  assert.strictEqual(blocks.verify.hidden, commands[tag] === '', tag);
  assert.strictEqual(blocks.verify.code.textContent, commands[tag], tag);
  bar.click('.vab-copy-btn', blocks.pull.copy);
  assert.strictEqual(copied, 'docker pull ghcr.io/o/app:' + tag);
  if (commands[tag] === '') return;
  bar.click('.vab-copy-btn', blocks.verify.copy);
  assert.strictEqual(copied, commands[tag], tag);
}
// Chosen in the bar, then in the list of versions of the page
for (const tag of ['1-plain', '1-other', '1-signed']) {
  bar.click('.vab-flavor-pill', { dataset: { value: tag.slice(2) } });
  expectImage(tag);
}
for (const tag of ['1-plain', '1-other', '1-signed']) {
  tabs.click('[role="tab"]', versions.find((version) => version.dataset.tag === tag));
  expectImage(tag);
}
NODE
    [ "$status" -eq 0 ] || { echo "$output" >&2; return 1; }
}

@test "the page script shows the packages, changes and history of the chosen image, zero as zero and the rest as unknown" {
    run node - "$ORIG_DIR/docs/site/assets/js" <<'NODE'
const fs = require('fs');
const vm = require('vm');
const assert = require('assert');
// The part of a DOM that the script uses
class Element {
  constructor() {
    this.children = []; this.dataset = {}; this.style = {}; this.attributes = {}; this.own = ''; this.hidden = false;
    this.classList = { add() {}, remove() {} };
  }
  set textContent(value) { this.children = []; this.own = String(value); }
  get textContent() { return this.own + this.children.map((child) => child.textContent).join('|'); }
  appendChild(child) { this.children.push(child); child.parent = this; return child; }
  remove() { this.parent.children = this.parent.children.filter((child) => child !== this); }
  setAttribute(name, value) { this.attributes[name] = value; }
  getAttribute(name) { return this.attributes[name] || null; }
  closest() { return null; }
  querySelector(selector) { return selector === '.lineage-grid' ? this.grid || null : null; }
  querySelectorAll(selector) { return selector.startsWith('.lineage-item') ? this.children.slice() : []; }
}
const byId = {};
['sbom-section', 'sbom-unknown', 'sbom-summary-metric', 'sbom-total-badge', 'sbom-platform', 'sbom-breakdown',
 'sbom-package-panel', 'changelog-section', 'changelog-empty', 'changelog-summary-metric', 'changelog-summary-badge',
 'changelog-table-wrap', 'history-section', 'history-summary-metric', 'history-table-wrap', 'build-arguments'
].forEach((id) => { byId[id] = new Element(); });
byId['build-arguments'].grid = new Element();
const tabs = {};
function tab(tag, data) { tabs[tag] = new Element(); tabs[tag].dataset = { tag, ...data }; }
const json = JSON.stringify;
tab('full', {
  imagePlatform: 'linux/amd64', buildArgs: json([{ name: 'A', value: '1' }]),
  sbomSummary: json({ total: 1, apk: 1 }), sbomPackages: json({ apk: [{ n: "it's <b>", v: '1' }] }),
  changelog: json({ summary: { added: 1, removed: 0, updated: 0 }, changes: [{ type: 'added', name: "it's <b>", version: '1' }] }),
  buildHistory: json([{ digest: 'sha256:' + 'a'.repeat(64), created: '2026-01-02T00:00:00Z', packages: 1,
                        changes: { added: 1, removed: 0, updated: 0 } }])
});
tab('zero', {
  imagePlatform: 'linux/amd64', sbomSummary: json({ total: 0 }), sbomPackages: '{}',
  changelog: json({ summary: { added: 0, removed: 0, updated: 0 }, changes: [] }),
  buildHistory: json([{ digest: 'sha256:' + 'b'.repeat(64), created: '2026-01-02T00:00:00Z', packages: 0,
                        changes: { added: 0, removed: 0, updated: 0 } }])
});
for (const count of [50, 51, 52]) {
  tab('changes-' + count, {
    imagePlatform: 'linux/amd64', sbomSummary: json({ total: 1, other: 1 }), sbomPackages: json({ other: [{ n: 'untyped', v: '3' }] }),
    changelog: json({ summary: { added: count, removed: 0, updated: 0 },
                      changes: Array.from({ length: count }, (_, i) => ({ type: 'added', name: 'package-' + (i + 1), version: '1' })) })
  });
}
tab('unsigned', {
  imagePlatform: 'windows/amd64',
  buildHistory: json([{ digest: 'sha256:' + 'c'.repeat(64), created: null, packages: null, changes: null }])
});
tab('unpublished', {});
const listeners = {};
global.window = global;
global.CustomEvent = class { constructor(type, options) { this.type = type; this.detail = options.detail; } };
global.document = {
  getElementById: (id) => byId[id] || null,
  createElement: () => new Element(),
  querySelector: (selector) => selector === '.variant-tag.selected' ? tabs.full
    : tabs[(selector.match(/data-tag="(.*)"/) || [])[1]] || null,
  querySelectorAll: () => [],
  addEventListener: (type, listener) => { (listeners[type] = listeners[type] || []).push(listener); },
  dispatchEvent: (event) => (listeners[event.type] || []).forEach((listener) => listener(event))
};
for (const file of ['variant-selection-model.js', 'phase-b-variant-payload.js', 'container-detail.js']) {
  vm.runInThisContext(fs.readFileSync(process.argv[2] + '/' + file, 'utf8'), { filename: file });
}
const text = (id) => byId[id].textContent;
const shown = (id) => byId[id].style.display !== 'none';
const choose = (tag) => document.dispatchEvent({ type: 'version-tabs-changed', detail: { tag } });
const row = () => byId['history-table-wrap'].children[0].children[1].children[0].textContent;

function expectFull() {
  assert.strictEqual(text('sbom-summary-metric'), '1 package · linux/amd64');
  assert.strictEqual(text('sbom-platform'), 'linux/amd64');
  assert.strictEqual(byId['sbom-unknown'].hidden, true);
  assert.strictEqual(text('changelog-summary-metric'), '+1 −0 ~0');
  assert.ok(text('changelog-table-wrap').includes("it's <b>"));
  assert.strictEqual(row(), '2026-01-02|sha256:aaaaaaaaaaaa|1|+1 −0 ~0');
  assert.strictEqual(byId['build-arguments'].hidden, false);
  assert.strictEqual(byId['build-arguments'].grid.textContent, 'A|1');
}
expectFull();
// The list of a type opens on a click, and a name stays text.
document.dispatchEvent({ type: 'click', target: {
  closest: (selector) => selector === '.sbom-type-chip-clickable' ? { dataset: { type: 'apk' } } : null } });
assert.ok(text('sbom-package-panel').endsWith("it's <b>|1"), text('sbom-package-panel'));

choose('zero');
assert.strictEqual(shown('sbom-section'), true);
assert.strictEqual(text('sbom-summary-metric'), '0 packages · linux/amd64');
assert.strictEqual(text('sbom-total-badge'), '0 packages');
assert.deepStrictEqual([shown('sbom-package-panel'), text('sbom-package-panel')], [false, '']);
assert.strictEqual(text('changelog-empty'), 'No package changed.');
assert.strictEqual(text('changelog-summary-metric'), '+0 −0 ~0');
assert.strictEqual(row(), '2026-01-02|sha256:bbbbbbbbbbbb|0|+0 −0 ~0');
assert.strictEqual(byId['build-arguments'].hidden, true);

choose('unsigned');
assert.strictEqual(shown('sbom-section'), false);
assert.strictEqual(byId['sbom-unknown'].hidden, false);
assert.strictEqual(text('sbom-summary-metric'), 'unknown');
assert.strictEqual(shown('changelog-section'), false);
assert.ok(text('changelog-empty').includes('are unknown'));
assert.strictEqual(text('changelog-summary-metric'), 'unknown');
assert.strictEqual(row(), 'unknown|sha256:cccccccccccc|unknown|unknown');

// The list of packages without a type opens like another, and the table of
// changes says how many it does not show.
choose('changes-52');
assert.strictEqual(text('sbom-breakdown'), 'other 1');
document.dispatchEvent({ type: 'click', target: {
  closest: (selector) => selector === '.sbom-type-chip-clickable' ? { dataset: { type: 'other' } } : null } });
assert.ok(text('sbom-package-panel').endsWith('untyped|3'), text('sbom-package-panel'));
const changes = () => byId['changelog-table-wrap'].children[0].children[1].children.map((child) => child.textContent);
for (const [count, after] of [[50, []], [51, ['1 more change not shown']], [52, ['2 more changes not shown']]]) {
  choose('changes-' + count);
  assert.ok(changes()[49].includes('package-50'), changes()[49]);
  assert.deepStrictEqual(changes().slice(50), after);
}

choose('unpublished');
assert.strictEqual(shown('history-section'), false);
assert.strictEqual(text('history-summary-metric'), 'unknown');

choose('full');
expectFull();
NODE
    [ "$status" -eq 0 ] || { echo "$output" >&2; return 1; }
}

@test "variant action bar no-script branches use the same absent-observation fallback as the component" {
    run node - "$ORIG_DIR/docs/site/_includes/variant-action-bar.html" <<'NODE'
const fs = require('fs');
const source = fs.readFileSync(process.argv[2], 'utf8');

function count(pattern) {
  return (source.match(pattern) || []).length;
}

const defaultSelection = /\{%- if _vab_observation_var\.tag == _vab_default_tag and _vab_observation_var\.publication_observation -%\}\s*\{%- assign _vab_default_publication_observation = _vab_observation_var\.publication_observation -%\}/g;
const rowFallback = /\{%- assign _ns_publication_observation = _ns_v\.publication_observation -%\}\s*\{%- unless _ns_publication_observation -%\}\s*\{%- assign _ns_publication_observation = _vab_default_publication_observation -%\}\s*\{%- endunless -%\}/g;
const exactReferenceGuard = /_ns_publication_observation\.registry == "ghcr\.io" and _ns_publication_observation\.repository == _vab_repository and _ns_publication_observation\.tag == _ns_v\.tag/g;

if (count(defaultSelection) !== 2 || count(rowFallback) !== 2 || count(exactReferenceGuard) !== 2) process.exit(1);
NODE
    [ "$status" -eq 0 ] || { echo "$output" >&2; return 1; }
}

@test "collect_variant_json: Code Scanning evidence without scan record is emitted" {
    TEST_TRIVY_SUMMARY='{"display_source":"code-scanning","last_scan":null,"as_of":"2026-09-05T00:00:00Z","counts":{"critical":1,"high":0,"medium":0,"low":0,"info":0},"top_advisories":[],"scan_record":null,"code_scanning":{"fetched_at":"2026-09-05T00:00:00Z","counts":{"critical":1,"high":0,"medium":0,"low":0,"info":0},"top_advisories":[]}}'

    run _collect_variant_yaml_with_trivy_summary
    [ "$status" -eq 0 ]
    run yq -e '.trivy_summary.display_source == "code-scanning" and .trivy_summary.counts.critical == 1' <<<"$output"
    [ "$status" -eq 0 ]
}

@test "collect_variant_json publishes unavailable evidence for a scan record that hides Code Scanning" {
    TEST_TRIVY_SUMMARY='{"display_source":"scan-record","last_scan":"2026-09-04T00:00:00Z","as_of":"2026-09-04T00:00:00Z","counts":{"critical":0,"high":0,"medium":0,"low":0,"info":0},"top_advisories":[],"scan_record":{"scan_at":"2026-09-04T00:00:00Z","counts":{"critical":0,"high":0,"medium":0,"low":0,"info":0}},"code_scanning":{"fetched_at":"2026-09-05T00:00:00Z","counts":{"critical":0,"high":1,"medium":0,"low":0,"info":0},"top_advisories":[]}}'

    run _collect_variant_yaml_with_trivy_summary
    [ "$status" -eq 0 ]
    run yq -e '.trivy_summary.display_source == "unavailable"' <<<"$output"
    [ "$status" -eq 0 ]
}

@test "collect_variant_json: unavailable evidence is emitted" {
    TEST_TRIVY_SUMMARY='{"display_source":"unavailable","last_scan":null,"as_of":null,"counts":{"critical":0,"high":0,"medium":0,"low":0,"info":0},"top_advisories":[],"scan_record":null,"code_scanning":null}'

    run _collect_variant_yaml_with_trivy_summary
    [ "$status" -eq 0 ]
    run yq -e '.trivy_summary.display_source == "unavailable"' <<<"$output"
    [ "$status" -eq 0 ]
}

@test "collect_variant_json: empty Trivy fallback publishes unavailable evidence" {
    TEST_TRIVY_SUMMARY='{}'

    run _collect_variant_yaml_with_trivy_summary
    [ "$status" -eq 0 ]
    run yq -e '.trivy_summary.display_source == "unavailable"' <<<"$output"
    [ "$status" -eq 0 ]
}

@test "collect_variant_json: malformed Trivy evidence publishes unavailable evidence" {
    TEST_TRIVY_SUMMARY='{"display_source":"bogus","counts":{"critical":0,"high":"2"}}'

    run _collect_variant_yaml_with_trivy_summary
    [ "$status" -eq 0 ]
    run yq -e '.trivy_summary.display_source == "unavailable"' <<<"$output"
    [ "$status" -eq 0 ]
}

@test "collect_variant_json: Trivy helper failure publishes unavailable evidence" {
    TEST_VARIANT_TRIVY_FAILURE=true

    run _collect_variant_yaml_with_trivy_summary
    [ "$status" -eq 0 ]
    run yq -e '.trivy_summary.display_source == "unavailable"' <<<"$output"
    [ "$status" -eq 0 ]
}

@test "the README files send to the guide and give no verification command" {
    # They are published as they are, on GitHub and in the page of each container.
    local readme
    for readme in "$ORIG_DIR"/README.md "$ORIG_DIR"/*/README.md; do
        run grep -nE "gh attestation verify|cosign verify" "$readme"
        [ "$status" -eq 1 ] || { echo "$readme: $output"; return 1; }
        ! grep -q "SBOM" "$readme" || grep -q "/docker-containers/verify-images/" "$readme" \
            || { echo "$readme speaks of the SBOM without a link to the guide"; return 1; }
    done
}

@test "collect_variants_json: a version lists the variants it lacks with the reason" {
    mkdir -p "$TEST_DIR/employees"
    cat > "$TEST_DIR/employees/variants.yaml" <<'YAML'
versions:
  - tag: "2"
    variants:
      - name: base
      - name: full
  - tag: "3"
    unavailable:
      - variants: [full]
        reason: "Not supported: yet"
    variants:
      - name: base
YAML
    collect_variant_json() { jq -nc --arg name "$3" '{name: $name}'; }

    run collect_variants_json employees "$TEST_DIR/employees" 3 "" true
    [ "$status" -eq 0 ]
    [ "$(jq -c '[.versions[] | {tag, unavailable}]' <<<"$output")" = \
        '[{"tag":"2","unavailable":null},{"tag":"3","unavailable":[{"variants":["full"],"reason":"Not supported: yet"}]}]' ]
}
