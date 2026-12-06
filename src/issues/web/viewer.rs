use super::*;

pub(super) fn read(app: &App, url: &str) -> Result<Value> {
    let query = parse_query(url)?;
    let input = query
        .get("url")
        .ok_or_else(|| Error::invalid("A viewer URL is required"))?;
    let (source, route) = crate::routes::viewer(input)?;
    if route.entity == "page" {
        let database = pages::database(app)?;
        let page = crate::pages::view(&database, &route.id)?;
        // Validate the actual file before returning a viewer link to it.
        if !page.deployment.is_empty() {
            crate::pages::content(&database, &page.deployment, &route.params["path"])?;
        }
        let mut content_url = None;
        if let Some(content) = pages::content_url(app, &page) {
            let mut content = source
                .join(&content)
                .map_err(|e| Error::invalid(e.to_string()))?;
            content
                .path_segments_mut()
                .unwrap()
                .pop()
                .extend(route.params["path"].split('/'));
            content.set_query(source.query());
            content.set_fragment(source.fragment());
            // Always load from the viewer's own service, never the supplied origin.
            content_url =
                Some(content.as_str()[content.origin().ascii_serialization().len()..].to_owned());
        }
        return Ok(json!({"ok":true,"page":page,"content_url":content_url}));
    }
    let operation = match route.entity.as_str() {
        "issue" => Operation::View {
            number: route.id.parse().unwrap(),
        },
        "artifact" => Operation::Artifact {
            operation: crate::artifacts::Operation::View {
                id: route.id.clone(),
            },
        },
        _ => unreachable!(),
    };
    let mut value = app.execute_at(
        route.project.clone(),
        operation,
        None,
        route.host.as_deref(),
    )?;
    let resource = &mut value[&route.entity];
    resource["body_html"] = json!(crate::markdown::render_fragment(
        resource["body"].as_str().unwrap_or_default()
    ));
    for comment in value["comments"].as_array_mut().into_iter().flatten() {
        comment["body_html"] = json!(crate::markdown::render_fragment(
            comment["body"].as_str().unwrap_or_default()
        ));
    }
    value["route"] = serde_json::to_value(route)?;
    Ok(value)
}
