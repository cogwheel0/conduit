//! The lit row of an open `/`, `@`, `#` or `$` menu. The rows of `$` come from two
//! places, the server's above the machine's, in either order: the skill that is lit
//! stays so as others come above it.

use super::*;

impl Entry {
    fn skill(&self) -> Option<&String> {
        match &self.pick {
            Pick::Skill(skill) => Some(&skill.id),
            _ => None,
        }
    }
}

impl ChatComposer {
    /// The menu is there, or its words changed. Rows there by then are of the words
    /// before, or stay where they are: none of them is held on to.
    pub(super) fn menu_opened(&mut self, cx: &mut Context<Self>) {
        let has_rows = !self.entries(cx).is_empty();
        if let Some(menu) = &mut self.menu {
            menu.had_rows = has_rows;
        }
    }

    /// Notes which skill an arrow key lit.
    pub(super) fn light_row(&mut self, cx: &mut Context<Self>) {
        let entries = self.entries(cx);
        if let Some(menu) = &mut self.menu {
            menu.lit = entries
                .get(menu.highlighted)
                .and_then(Entry::skill)
                .cloned();
        }
    }

    /// The store has other rows, or another model for the next message, whose
    /// machine is asked then.
    pub(super) fn follow_skills(&mut self, cx: &mut Context<Self>) {
        let Some(query) = (self.menu.as_ref())
            .filter(|m| m.trigger.kind == TriggerKind::Skill)
            .map(|m| m.trigger.query.clone())
        else {
            return;
        };
        self.composer
            .update(cx, |c, cx| c.search_terminal_skills(&query, cx));
        let entries = self.entries(cx);
        let Some(menu) = &mut self.menu else {
            return;
        };
        let first_rows = !std::mem::replace(&mut menu.had_rows, !entries.is_empty());
        let Some(lit) = &menu.lit else {
            if first_rows {
                self.light_row(cx);
            }
            return;
        };
        let at = entries.iter().position(|e| e.skill() == Some(lit));
        if at == Some(menu.highlighted) {
            return;
        }
        menu.highlighted = at.unwrap_or(0);
        self.light_row(cx);
        self.show_menu_row(cx);
    }

    /// Scrolls the open menu to its highlighted row, as [`Self::menu_view`]
    /// lays the rows out: under one heading, or each group under its own.
    pub(super) fn show_menu_row(&self, cx: &mut Context<Self>) {
        let Some(menu) = &self.menu else {
            return;
        };
        let entries = self.entries(cx);
        let mut headings = 0;
        let mut group = None;
        for entry in entries.iter().take(menu.highlighted + 1) {
            if entry.group.is_some() && entry.group != group {
                group = entry.group.clone();
                headings += 1;
            }
        }
        if entries.iter().all(|e| e.group.is_none()) {
            headings = 1;
        }
        // The first row brings its heading along.
        menu.scroll.scroll_to_item(match menu.highlighted {
            0 => 0,
            row => row + headings,
        });
    }
}
