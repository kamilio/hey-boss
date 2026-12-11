use super::*;

#[test]
#[ignore = "requires Chrome and a built hey-boss CLI"]
fn diagrams_keep_readable_labels_safe_source_and_working_zoom() {
    let f = installed_fixture();
    let (project, _) = Scenario::ArtifactDiagrams.destination();
    f.init(project).unwrap();
    seed::seed(&f, Scenario::ArtifactDiagrams, project).unwrap();
    let (_server, base) = web(&f, project);
    let mut p = Page::open("about:blank");
    p.command(
        "Emulation.setDeviceMetricsOverride",
        json!({"width":1440,"height":1000,"mobile":false,"deviceScaleFactor":1}),
    )
    .unwrap();
    p.command("Page.enable", json!({})).unwrap();
    p.command("Page.addScriptToEvaluateOnNewDocument",json!({"source":"window.problems=[];addEventListener('error',e=>problems.push(e.message));document.addEventListener('securitypolicyviolation',e=>problems.push(e.violatedDirective));window.el=s=>document.querySelector(s);window.fig=i=>document.querySelectorAll('.artifact-diagram')[i]"})).unwrap();
    p.command(
        "Page.navigate",
        json!({"url":format!("{base}/artifacts#project=named%3AFlowchart+QA")}),
    )
    .unwrap();
    p.wait("!!el('.artifact-row-link')");
    p.eval("el('.artifact-row-link').click()").unwrap();
    p.wait("fig(0)?.dataset.state==='ready'");
    assert_eq!(p.eval("[document.querySelectorAll('.artifact-diagram').length,document.querySelectorAll('pre > code.language-js').length]").unwrap(),json!([4,1]));
    assert_eq!(p.eval("(()=>{const s=getComputedStyle(fig(0).querySelector('.node text'));return s.stroke==='none' && parseFloat(s.fontSize)>=14 && fig(0).querySelectorAll('svg text').length>10 && fig(0).querySelectorAll('.edgePath,.edgePaths path').length>10})()").unwrap(),true);
    p.eval("fig(1).scrollIntoView({block:'center'})").unwrap();
    p.wait("fig(1).dataset.state==='ready'");
    assert_eq!(p.eval("(()=>{const stage=fig(1).querySelector('.artifact-diagram-stage');return stage.clientHeight>560 && stage.scrollHeight<=stage.clientHeight+1})()").unwrap(),true,"Tall diagrams must grow past the former height cap");
    p.eval("fig(2).scrollIntoView({block:'center'})").unwrap();
    p.wait("fig(2).dataset.state==='error' && fig(2).querySelector('details').open");
    assert_eq!(
        p.eval("fig(2).querySelector('code').textContent.trim()")
            .unwrap(),
        "flowchart LR\n A[Broken"
    );
    p.eval("fig(3).scrollIntoView({block:'center'})").unwrap();
    p.wait("['ready','error'].includes(fig(3).dataset.state)");
    assert_eq!(p.eval("!window.diagramPwned && !fig(3).querySelector('svg script,svg foreignObject,svg a[href^=javascript]')").unwrap(),true);
    let expand = |p: &mut Page| {
        p.eval("window.inlineHeight=fig(0).getBoundingClientRect().height;fig(0).querySelector('[data-expand]').click()")
            .unwrap();
        p.wait("el('.artifact-diagram-dialog')?.open");
    };
    let close = |p: &mut Page| {
        key(p, "Escape", "Escape", 27, "");
        p.wait("!el('.artifact-diagram-dialog') && document.activeElement===fig(0).querySelector('[data-expand]') && !!fig(0).querySelector('svg')");
    };
    for theme in ["light", "dark"] {
        p.command("Emulation.setEmulatedMedia",json!({"features":[{"name":"prefers-color-scheme","value":theme},{"name":"prefers-reduced-motion","value":"reduce"}]})).unwrap();
        for (width, height) in [(1440, 1000), (820, 1180), (390, 844), (320, 740)] {
            p.command(
                "Emulation.setDeviceMetricsOverride",
                json!({"width":width,"height":height,"mobile":false,"deviceScaleFactor":1}),
            )
            .unwrap();
            p.eval("fig(0).scrollIntoView({block:'center'})").unwrap();
            p.wait("fig(0).dataset.state==='ready' && document.documentElement.scrollWidth<=innerWidth+1");
            assert_eq!(p.eval("(()=>{const stage=fig(0).querySelector('.artifact-diagram-stage'),svg=stage.querySelector('svg'),r=svg.getBoundingClientRect();return stage.scrollHeight<=stage.clientHeight+1 && stage.scrollWidth<=stage.clientWidth+1 && r.height>0 && r.width<=stage.clientWidth+1 && Math.abs(r.width/r.height-svg.viewBox.baseVal.width/svg.viewBox.baseVal.height)<.01})()").unwrap(),true,"Inline diagrams must fit the text width at full height without internal scrolling");
            p.eval("document.activeElement.blur()").unwrap();
            p.command(
                "Input.dispatchMouseEvent",
                json!({"type":"mouseMoved","x":0,"y":0}),
            )
            .unwrap();
            assert_eq!(
                p.eval("getComputedStyle(fig(0).querySelector('[data-expand]')).opacity")
                    .unwrap(),
                "0"
            );
            p.eval("fig(0).querySelector('[data-expand]').focus({preventScroll:true})")
                .unwrap();
            assert_eq!(
                p.eval("getComputedStyle(fig(0).querySelector('[data-expand]')).opacity")
                    .unwrap(),
                "1"
            );
            p.eval("document.activeElement.blur()").unwrap();
            assert_eq!(p.eval("[...fig(0).querySelectorAll('.edgeLabel rect')].every(n=>getComputedStyle(n).opacity==='1')").unwrap(),true,"Edge label backgrounds must hide connectors behind text");
            let size = p.command("Page.getLayoutMetrics", json!({})).unwrap();
            capture(
                &mut p,
                "out/artifact-diagrams",
                &format!("{theme}-{width}"),
                json!({"format":"png","captureBeyondViewport":true,"clip":{"x":0,"y":0,"width":size["cssContentSize"]["width"],"height":size["cssContentSize"]["height"],"scale":1}}),
            );
            expand(&mut p);
            assert_eq!(
                p.eval("Math.abs(fig(0).getBoundingClientRect().height-inlineHeight)<1")
                    .unwrap(),
                true,
                "Expanding must preserve the document layout: {:?}",
                p.eval("[inlineHeight,fig(0).getBoundingClientRect().height,fig(0).querySelector('.artifact-diagram-stage').style.height]").unwrap()
            );
            assert_eq!(
                p.eval("el('.artifact-diagram-dialog output').textContent")
                    .unwrap(),
                "100%",
                "Expand should preserve natural label size"
            );
            p.wait("(()=>{const r=el('.artifact-diagram-dialog').getBoundingClientRect();return r.left>=0 && r.right<=innerWidth+1 && r.top>=0 && r.bottom<=innerHeight+1})()");
            assert_eq!(p.eval("new Set([...document.querySelectorAll('[id]')].map(n=>n.id)).size===document.querySelectorAll('[id]').length").unwrap(),true);
            screenshot(
                &mut p,
                "out/artifact-diagrams",
                &format!("{theme}-{width}-expanded"),
            );
            p.eval("window.zoom=()=>parseInt(el('.artifact-diagram-dialog output').textContent);el('.artifact-diagram-dialog [data-in]').click()").unwrap();
            assert_eq!(p.eval("zoom()>100").unwrap(), true);
            p.eval("el('.artifact-diagram-dialog [data-fit]').click()")
                .unwrap();
            assert_eq!(p.eval("zoom()>0 && zoom()<=100 && el('.artifact-diagram-viewport').scrollWidth<=el('.artifact-diagram-viewport').clientWidth+1").unwrap(),true);
            p.eval("el('.artifact-diagram-dialog [data-actual]').click()")
                .unwrap();
            assert_eq!(p.eval("zoom()").unwrap(), 100);
            close(&mut p);
        }
    }
    p.eval("el('.artifact-menu summary').click();el('#artifact-edit-browser').click();el('#artifact-preview').click()").unwrap();
    p.wait("!!el('#artifact-edit-preview .artifact-diagram svg')");
    p.eval("el('#artifact-preview').click()").unwrap();
    assert_eq!(
        p.eval("el('#artifact-body').value").unwrap(),
        include_str!("recovery-flow.md")
    );
    p.eval("el('#artifact-cancel').click()").unwrap();
    p.wait("fig(0)?.dataset.state==='ready'");
    p.eval("const heading=[...document.querySelectorAll('#artifact-reading h2')].find(n=>n.textContent==='Ordinary code'); heading.scrollIntoView({block:'center'}); new Promise(done=>requestAnimationFrame(()=>requestAnimationFrame(done)))").unwrap();
    p.eval("const range=document.createRange();range.selectNodeContents(heading);getSelection().removeAllRanges();getSelection().addRange(range);el('#artifact-reading').dispatchEvent(new Event('pointerup'));el('#artifact-selection-comment').click();el('#artifact-comment').value='Diagram-safe anchor';el('#artifact-comment-form').requestSubmit()").unwrap();
    p.wait("el('#artifact-threads').innerText.includes('Diagram-safe anchor')");
    assert_eq!(p.eval("el('#artifact-threads blockquote').innerText==='Ordinary code' && !el('#artifact-threads').innerText.includes('Outdated selection')").unwrap(),true);
    assert_eq!(p.eval("problems").unwrap(), json!([]));
}
