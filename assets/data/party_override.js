function main(config) {
  'use strict';
  const plan = /*__PARTY_PLAN__*/null;
  const fail = code => { throw new Error(code); };
  const object = v => v !== null && typeof v === 'object' && !Array.isArray(v);
  const check = (v, depth = 0, budget = {nodes: 0, chars: 0}, seen = new Set()) => {
    if (depth > 48 || ++budget.nodes > 150000) fail('PARTY_RESULT_LIMIT');
    if (v === null || typeof v === 'boolean') return;
    if (typeof v === 'number' && Number.isFinite(v)) return;
    if (typeof v === 'string') {
      budget.chars += v.length;
      if (budget.chars > 4194304) fail('PARTY_RESULT_LIMIT');
      return;
    }
    if (typeof v !== 'object' || seen.has(v)) fail('PARTY_RESULT_DATA');
    seen.add(v);
    if (Array.isArray(v)) {
      for (const item of v) check(item, depth + 1, budget, seen);
    } else {
      if (Object.getPrototypeOf(v) !== Object.prototype && Object.getPrototypeOf(v) !== null) {
        fail('PARTY_RESULT_DATA');
      }
      for (const k of Object.keys(v)) {
        safe(k);
        budget.chars += k.length;
        if (budget.chars > 4194304) fail('PARTY_RESULT_LIMIT');
        check(v[k], depth + 1, budget, seen);
      }
    }
    seen.delete(v);
  };
  const safe = k => {
    if (!k || ['__proto__', 'constructor', 'prototype'].includes(k)) fail('PARTY_OVERRIDE_KEY');
  };
  const unwrap = k => k.startsWith('<') && k.endsWith('>') ? k.slice(1, -1) : k;
  const clone = v => JSON.parse(JSON.stringify(v));
  const merge = (target, patch, override) => {
    if (!object(target) || !object(patch)) fail('PARTY_OVERRIDE_MAPPING');
    for (const [raw, value] of Object.entries(patch)) {
      let k = raw;
      if (object(value)) {
        const replace = k.endsWith('!');
        k = unwrap(replace ? k.slice(0, -1) : k);
        safe(k);
        if (replace) target[k] = clone(value);
        else {
          if (target[k] == null) target[k] = {};
          merge(target[k], value, override);
        }
      } else if (Array.isArray(value)) {
        const prepend = override && k.startsWith('+');
        const append = override && !prepend && k.endsWith('+');
        k = unwrap(prepend ? k.slice(1) : append ? k.slice(0, -1) : k);
        safe(k);
        if (prepend || append) {
          const old = target[k] == null ? [] : target[k];
          if (!Array.isArray(old)) fail('PARTY_OVERRIDE_SEQUENCE');
          target[k] = prepend ? [...clone(value), ...old] : [...old, ...clone(value)];
        } else target[k] = clone(value);
      } else {
        safe(k);
        target[k] = value;
      }
    }
    return target;
  };
  const nonempty = v => typeof v === 'string' ? v.trim().length > 0 :
    Array.isArray(v) ? v.length > 0 : object(v) && Object.keys(v).length > 0;
  const guarded = plan.dns && !plan.dns.force && !plan.dns.disableGuard && object(config.dns) &&
    ['proxy-server-nameserver', 'proxy-server-nameserver-policy', 'nameserver-policy']
      .some(k => nonempty(config.dns[k]));
  const quiet = Object.freeze(Object.fromEntries(
    ['log','info','warn','error','debug','trace'].map(k => [k, () => {}])));
  globalThis.console = quiet;
  const apply = (c, patch, index) => {
    if (patch.ext === 'yaml') return merge(c, patch.content, true);
    try {
      const fn = new Function('console', '"use strict";\n' + patch.content +
        '\n;return typeof main === "function" ? main : null;')(quiet);
      if (typeof fn !== 'function') fail('PARTY_SCRIPT_MAIN');
      const result = fn(clone(c));
      if (!object(result)) fail('PARTY_SCRIPT_RESULT');
      check(result);
      return clone(result);
    } catch (_) {
      fail('PARTY_JS_OVERRIDE_' + index);
    }
  };
  const rules = (c, data) => {
    if (!Object.keys(data).length) return c;
    let current = c.rules == null ? [] : [...c.rules];
    if (!Array.isArray(c.rules) && c.rules != null) fail('PARTY_RULE_LIST');
    for (const k of ['prepend', 'append']) {
      const normal = [];
      for (const rule of data[k] || []) {
        const parts = rule.split(',');
        if (parts.length >= 3 && parts[0].trim() !== '' &&
            !Number.isNaN(Number(parts[0]))) {
          const offset = Number(parts[0]);
          if (!Number.isSafeInteger(offset) || offset < 0) fail('PARTY_RULE_OFFSET');
          const distance = Math.min(offset, current.length);
          current.splice(k === 'append' ? current.length - distance : distance, 0, parts.slice(1).join(','));
        } else normal.push(rule);
      }
      current = k === 'prepend' ? [...normal, ...current] : [...current, ...normal];
    }
    const deleted = new Set(data.delete || []);
    c.rules = current.filter(rule => !deleted.has(Array.isArray(rule) ? rule.join(',') : rule));
    return c;
  };
  let output = clone(config);
  plan.overrides.forEach((p, i) => {
    if (p.id !== 'smart-core-override') output = apply(output, p, i + 1);
  });
  output = rules(output, plan.rules);
  plan.overrides.forEach((p, i) => {
    if (p.id === 'smart-core-override') output = apply(output, p, i + 1);
  });
  merge(output, plan.routing, false);
  if (plan.dns && (plan.dns.control || plan.dns.force) && !guarded) {
    const dns = {
      enable: true, ipv6: false, 'enhanced-mode': 'fake-ip', 'fake-ip-range': '198.18.0.1/16',
      'fake-ip-filter': ['*','+.lan','+.local','time.*.com','ntp.*.com','+.market.xiaomi.com'],
      'use-hosts': false, 'use-system-hosts': false, 'respect-rules': false,
      'default-nameserver': ['tls://223.5.5.5'],
      nameserver: ['https://doh.pub/dns-query','https://dns.alidns.com/dns-query'],
      'proxy-server-nameserver': ['https://doh.pub/dns-query','https://dns.alidns.com/dns-query'],
      'direct-nameserver': [], fallback: [],
      'fallback-filter': {geoip: true, 'geoip-code': 'CN', ipcidr: ['240.0.0.0/4','0.0.0.0/32'],
        domain: ['+.google.com','+.facebook.com','+.youtube.com']},
    };
    merge(dns, plan.dns.dns || {}, false);
    if (plan.dns.force) dns.enable = true;
    if (plan.dns.usePolicy || plan.dns.force) {
      if (object(plan.dns.savedPolicy) && nonempty(plan.dns.savedPolicy)) {
        dns['nameserver-policy'] = clone(plan.dns.savedPolicy);
      }
    } else delete dns['nameserver-policy'];
    delete dns.listen;
    delete dns['listen-routing-mark'];
    merge(output, {dns, ...(plan.dns.hosts ? {hosts: plan.dns.hosts} : {})}, false);
    if (plan.dns.force && Object.hasOwn(dns, 'nameserver-policy')) {
      output.dns['nameserver-policy'] = clone(dns['nameserver-policy']);
    }
  }
  const topKeys = new Set([
    'mixed-port','port','socks-port','allow-lan','authentication','skip-auth-prefixes',
    'mode','log-level','ipv6','unified-delay','tcp-concurrent','find-process-mode',
    'interface-name','routing-mark','keep-alive-idle','keep-alive-interval','disable-keep-alive',
    'global-ua','etag-support','proxies','proxy-groups','proxy-providers','rule-providers','rules',
    'dns','tun','sniffer','hosts','geox-url','geo-auto-update','geo-update-interval','profile','mitm',
    'redir-port','tproxy-port','sub-rules','ntp','mesh','tls','experimental','external-controller',
    'secret','external-controller-cors','external-ui','external-ui-name','bind-address',
    'lan-allowed-ips','lan-disallowed-ips','listeners','tunnels','ss-config','vmess-config','tuic-server',
    'memory-watchdog','memory-limit','memory-safety-margin','memory-report-only','iptables',
    'clash-for-android','inbound-tfo','inbound-mptcp','external-controller-pipe','external-controller-unix',
    'external-controller-tls','external-controller-routing-mark','external-ui-url','external-doh-server',
    'global-client-fingerprint','lgbm-auto-update','lgbm-update-interval','lgbm-url',
    'geodata-mode','geodata-loader','geosite-matcher',
  ]);
  if (Object.keys(output).some(k => !topKeys.has(k))) fail('PARTY_CONCORD_UNKNOWN_FIELD');
  const accepted = new Set(plan.compatibility || []);
  const fingerprint = output['global-client-fingerprint'];
  if (fingerprint != null && typeof fingerprint !== 'string') fail('PARTY_CONCORD_GLOBAL_FINGERPRINT_INVALID');
  if (nonempty(fingerprint) && !accepted.has('global-client-fingerprint')) fail('PARTY_CONCORD_GLOBAL_FINGERPRINT');
  if (output['lgbm-auto-update'] === true) fail('PARTY_CONCORD_LGBM_AUTO_UPDATE');
  if (nonempty(output['lgbm-url'])) fail('PARTY_CONCORD_LGBM_URL');
  const android = output['clash-for-android'];
  if (android != null) {
    if (!object(android) || Object.keys(android).some(k => !['append-system-dns', 'ui-subtitle-pattern'].includes(k))) {
      fail('PARTY_CONCORD_ANDROID_UNSUPPORTED');
    }
    if (android['append-system-dns'] != null && android['append-system-dns'] !== false) fail('PARTY_CONCORD_ANDROID_DNS');
    if (android['ui-subtitle-pattern'] != null && typeof android['ui-subtitle-pattern'] !== 'string') fail('PARTY_CONCORD_ANDROID_UNSUPPORTED');
    if (nonempty(android) && !accepted.has('clash-for-android')) fail('PARTY_CONCORD_ANDROID_METADATA');
  }
  if (output.iptables && output.iptables.enable === true) fail('PARTY_CONCORD_IPTABLES');
  for (const group of output['proxy-groups'] || []) {
    if (group.uselightgbm === true || group.collectdata === true || group['prefer-asn'] === true || (typeof group['sample-rate'] === 'number' && group['sample-rate'] > 0)) fail('PARTY_CONCORD_SMART_MODEL');
  }
  if (output.profile && Object.hasOwn(output.profile, 'smart-collector-size')) fail('PARTY_CONCORD_SMART_MODEL');
  if (object(output.dns)) {
    const dnsKeys = new Set(['enable','enhanced-mode','nameserver','default-nameserver',
      'nameserver-policy','proxy-server-nameserver','direct-nameserver',
      'direct-nameserver-follow-policy','use-hosts','use-system-hosts','respect-rules',
      'fake-ip-range','fake-ip-filter','fake-ip-filter-mode','fake-ip-ttl','ipv6','fallback',
      'fallback-lazy-query','fallback-filter','ipv6-timeout','prefer-h3','cache-algorithm',
      'cache-max-size','fake-ip-range6','proxy-server-nameserver-policy','listen','listen-routing-mark']);
    if (Object.keys(output.dns).some(k => !dnsKeys.has(k))) fail('PARTY_CONCORD_UNKNOWN_DNS_FIELD');
  }
  for (const key of ['proxy-providers', 'rule-providers']) {
    for (const provider of Object.values(output[key] || {})) {
      if (provider.type === 'file') fail('PARTY_LOCAL_PROVIDER');
      if (provider.url != null && !/^https?:\/\//i.test(provider.url)) fail('PARTY_PROVIDER_URL');
    }
  }
  check(output);
  return output;
}
