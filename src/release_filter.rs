use crate::archive::Entry;
use crate::model::Release;

pub struct Filter {
    query: String,
}

impl Filter {
    pub fn new(text: &str) -> Self {
        Self {
            query: text.trim().to_lowercase(),
        }
    }

    fn contains(&self, field: &str) -> bool {
        field.to_lowercase().contains(&self.query)
    }

    fn matches_ids(&self, run_id: u64, attempt: u32) -> bool {
        self.contains(&format!("run {run_id}")) || self.contains(&format!("attempt {attempt}"))
    }

    pub fn matches_release(&self, r: &Release) -> bool {
        self.query.is_empty()
            || [&r.title, &r.repository, &r.url]
                .iter()
                .any(|s| self.contains(s))
            || r.sha.as_deref().is_some_and(|s| self.contains(s))
            || self.matches_ids(r.run_id, r.attempt)
            || r.files.iter().any(|s| self.contains(s))
            || r.failed_step.as_deref().is_some_and(|s| self.contains(s))
            || (r.retryable() && self.contains("failed"))
    }

    pub fn matches_entry(&self, e: &Entry) -> bool {
        self.query.is_empty()
            || [
                e.title.as_str(),
                &e.repository,
                &e.url,
                &e.status,
                e.status_label(),
            ]
            .iter()
            .any(|s| self.contains(s))
            || [
                e.sha.as_deref(),
                e.reference.as_deref(),
                e.failed_step.as_deref(),
            ]
            .into_iter()
            .flatten()
            .any(|s| self.contains(s))
            || self.matches_ids(e.run_id, e.attempt)
            || e.number.is_some_and(|n| {
                self.contains(&format!("run {n}")) || self.contains(&format!("#{n}"))
            })
            || e.files.iter().any(|s| self.contains(s))
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use chrono::Utc;

    #[test]
    fn filters_both_lists_by_title_sha_run_and_attempt() {
        let sha = "a9d472d8de61db1180c49240d19f14cbaa762f1b";
        let r = Release {
            title: "Example #8 · rehearsal on main · a9d472d".into(),
            repository: "example/memory".into(),
            run_id: 48_946_297_986,
            attempt: 2,
            sha: Some(sha.into()),
            ..Default::default()
        };
        let mut entry = Entry::from_release(&r, "success", Utc::now());
        entry.number = Some(8);
        for query in [
            r.title.as_str(),
            "  A9D472D ",
            sha,
            "#8",
            "48946297986",
            "attempt 2",
            "EXAMPLE/memory",
            "   ",
        ] {
            let filter = Filter::new(query);
            assert!(filter.matches_release(&r), "{query}");
            assert!(filter.matches_entry(&entry), "{query}");
        }
        for query in ["#27", "attempt 3", "f0e4d3c"] {
            let filter = Filter::new(query);
            assert!(!filter.matches_release(&r), "{query}");
            assert!(!filter.matches_entry(&entry), "{query}");
        }
        assert!(Filter::new("Succeeded").matches_entry(&entry));
        entry.sha = None;
        assert!(Filter::new("a9d472d").matches_entry(&entry));
    }
}
