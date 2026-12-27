(paused => {
  const ancestors = location.ancestorOrigins
  const topHost = ancestors && ancestors.length ? new URL(ancestors[ancestors.length - 1]).hostname : location.hostname
  if (paused.includes(topHost)) return
  const matches = domain => location.hostname === domain || location.hostname.endsWith('.' + domain)
  const generic = [], specific = [], text = [], exceptions = new Set()
  let skipGeneric = false
  for (const line of 'RULE_DATA'.split('\n')) {
    if (line.startsWith('@@')) {
      const [pattern, domains] = line.slice(2).split('$generichide,domain=')
      if (domains) skipGeneric = skipGeneric || domains.split('|').some(matches)
      else if (pattern.startsWith('||')) {
        const host = pattern.slice(2).split('^')[0]
        if (pattern.includes('^')) skipGeneric = skipGeneric || matches(host)
        else {
          const parts = host.split('$generichide')[0].split('*')
          const url = location.hostname + location.pathname + location.search
          skipGeneric = skipGeneric || url.startsWith(parts[0]) && (!parts[1] || url.includes(parts[1]))
        }
      } else skipGeneric = skipGeneric || location.href.includes(pattern.split('$')[0])
      continue
    }
    const parts = /^([^#]*)#([@?]?)#(.+)$/.exec(line)
    if (!parts) continue
    const [, domains, type, selector] = parts
    if (!domains) generic.push(selector)
    else if (domains.split(',').some(matches)) {
      if (type === '@') exceptions.add(selector)
      else if (selector.endsWith(':has-text(Shorts)')) text.push(selector.split(':has-text')[0])
      else specific.push(selector)
    }
  }
  if (!skipGeneric) specific.push(...generic)
  const css = specific.filter(s => !exceptions.has(s)).map(s => s + '{display:none!important}').join('\n')
  if (css && 'adoptedStyleSheets' in document && CSSStyleSheet.prototype.replaceSync) {
    const sheet = new CSSStyleSheet()
    sheet.replaceSync(css)
    document.adoptedStyleSheets = [...document.adoptedStyleSheets, sheet]
  } else if (css) {
    const style = document.createElement('style')
    style.textContent = css
    const install = new MutationObserver(() => {
      if (!document.documentElement) return
      install.disconnect()
      document.documentElement.appendChild(style)
    })
    if (document.documentElement) document.documentElement.appendChild(style)
    else install.observe(document, {childList:true})
  }
  if (!text.length) return
  const selector = text.join(',')
  const update = () => {
    for (const node of document.querySelectorAll(selector)) {
      if (node.textContent.includes('Shorts')) node.style.setProperty('display', 'none', 'important')
    }
  }
  new MutationObserver(update).observe(document, {childList:true, characterData:true, subtree:true})
  update()
})
