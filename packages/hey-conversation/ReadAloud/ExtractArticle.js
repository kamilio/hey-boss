function extractReadableArticle(document) {
    const selection = document.defaultView?.getSelection()?.toString().trim();
    if (selection) return {title: 'Selected text', text: selection, source: document.location?.hostname || ''};
    const root = document.body?.cloneNode(true);
    if (!root) return {title: '', text: '', source: ''};
    root.querySelectorAll('script, style, noscript, template, nav, footer, aside, form, button, input, select, textarea, svg, canvas, iframe, [hidden], [aria-hidden="true"], [role="navigation"], [role="banner"], [role="contentinfo"], [role="dialog"], [class*="cookie"], [id*="cookie"]').forEach(node => node.remove());
    const normalize = text => text.replace(/[\t \u00a0]+/g, ' ').replace(/\s*\n\s*/g, '\n').trim();
    const textOf = node => {
        const copy = node.cloneNode(true);
        copy.querySelectorAll('br').forEach(node => node.replaceWith('\n'));
        copy.querySelectorAll('p, h1, h2, h3, h4, li, blockquote, pre, div, section').forEach(node => node.append('\n\n'));
        return normalize(copy.textContent || '').replace(/\n{3,}/g, '\n\n');
    };
    const score = node => {
        const length = textOf(node).length;
        const links = [...node.querySelectorAll('a')].reduce((sum, a) => sum + (a.textContent || '').length, 0);
        const prose = [...node.querySelectorAll('p')].filter(p => (p.textContent || '').trim().length > 40).length;
        return (length - links * 2) * (prose ? 1 : 0.2);
    };
    let candidates = [...root.querySelectorAll('article, main, [role="main"], [itemprop="articleBody"]')];
    if (!candidates.length) candidates = [...root.querySelectorAll('section, div')].filter(node => node.querySelectorAll('p').length >= 2);
    candidates.sort((a, b) => score(b) - score(a));
    const article = candidates[0] || root;
    const text = textOf(article);
    const prose = article.querySelectorAll('p').length;
    const linkLength = [...article.querySelectorAll('a')].reduce((sum, a) => sum + (a.textContent || '').length, 0);
    // Menus, empty app shells and error pages do not become a spoken article.
    const readable = text.length >= 80 && (prose > 0 || candidates.length > 0) && linkLength < text.length * 0.6;
    return {title: normalize(article.querySelector('h1')?.textContent || document.title || 'Web article'), text: readable ? text : '', source: document.location?.hostname || ''};
}
var ExtensionPreprocessingJS = {
    run: function(arguments) { arguments.completionFunction(extractReadableArticle(document)); }
};
