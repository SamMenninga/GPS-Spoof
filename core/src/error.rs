use idevice::IdeviceError;

pub type Result<T> = std::result::Result<T, Error>;

/// `code` tells the app which setup step to point at, `message` is shown as is.
#[derive(Debug)]
pub struct Error {
    pub code: &'static str,
    pub message: String,
}

impl Error {
    pub fn new(code: &'static str, message: impl Into<String>) -> Self {
        Self {
            code,
            message: message.into(),
        }
    }

    pub fn device(step: &str, error: IdeviceError) -> Self {
        // Several variants print a generic label and keep the detail inside.
        let detail = match &error {
            IdeviceError::Socket(e) => e.to_string(),
            IdeviceError::InternalError(e) => e.clone(),
            other => other.to_string(),
        };
        Self::new("device", format!("{step}: {detail}"))
    }

    /// Flattens a sign-in or portal report into one line, outermost context first.
    pub fn portal(report: rootcause::Report) -> Self {
        let mut parts: Vec<String> = Vec::new();
        for node in report.iter_reports() {
            let line = node.format_current_context().to_string();
            let line = line.lines().next().unwrap_or_default().trim().to_owned();
            if !line.is_empty() && !parts.contains(&line) {
                parts.push(line);
            }
        }
        Self::new("portal", parts.join(": "))
    }
}
