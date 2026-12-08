use super::FileStamp;

impl FileStamp {
    /// Model a filesystem that provides identity metadata but no modification time.
    #[must_use]
    pub fn without_modification_time(self) -> Self {
        Self {
            modified: None,
            ..self
        }
    }
}
