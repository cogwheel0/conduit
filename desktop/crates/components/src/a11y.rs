//! Accessibility a drawn control needs that GPUI has no setter for.
//!
//! GPUI writes no disabled state on a node, so a greyed control reaches
//! UIA, AT-SPI and VoiceOver as one that takes input (☰'s greyed rows said
//! `IsEnabled=True`). [`A11yDisabledExt::a11y_disabled`] wraps the control's
//! element, adding no layout, focus stop or node of its own, and marks the
//! node it writes disabled.

use gpui_kit::{
    A11ySubtreeBuilder, App, Bounds, Element, ElementId, GlobalElementId, InspectorElementId,
    InteractiveElement, Interactivity, IntoElement, LayoutId, Pixels, Role, Window, accesskit,
};

/// A control's element whose accessibility node may be marked disabled.
pub struct A11yDisabled<E> {
    inner: E,
    disabled: bool,
}

/// Marks a control's accessibility node disabled while `disabled` holds.
/// The last call on the control's builder chain.
pub trait A11yDisabledExt: Sized {
    fn a11y_disabled(self, disabled: bool) -> A11yDisabled<Self>;
}

impl<E: Element + InteractiveElement> A11yDisabledExt for E {
    fn a11y_disabled(self, disabled: bool) -> A11yDisabled<Self> {
        A11yDisabled {
            inner: self,
            disabled,
        }
    }
}

impl<E: Element> IntoElement for A11yDisabled<E> {
    type Element = Self;

    fn into_element(self) -> Self {
        self
    }
}

impl<E: InteractiveElement> InteractiveElement for A11yDisabled<E> {
    fn interactivity(&mut self) -> &mut Interactivity {
        self.inner.interactivity()
    }
}

impl<E: Element> Element for A11yDisabled<E> {
    type RequestLayoutState = E::RequestLayoutState;
    type PrepaintState = E::PrepaintState;

    fn id(&self) -> Option<ElementId> {
        self.inner.id()
    }

    fn source_location(&self) -> Option<&'static std::panic::Location<'static>> {
        self.inner.source_location()
    }

    fn request_layout(
        &mut self,
        id: Option<&GlobalElementId>,
        inspector: Option<&InspectorElementId>,
        window: &mut Window,
        cx: &mut App,
    ) -> (LayoutId, Self::RequestLayoutState) {
        self.inner.request_layout(id, inspector, window, cx)
    }

    fn prepaint(
        &mut self,
        id: Option<&GlobalElementId>,
        inspector: Option<&InspectorElementId>,
        bounds: Bounds<Pixels>,
        layout: &mut Self::RequestLayoutState,
        window: &mut Window,
        cx: &mut App,
    ) -> Self::PrepaintState {
        self.inner
            .prepaint(id, inspector, bounds, layout, window, cx)
    }

    fn paint(
        &mut self,
        id: Option<&GlobalElementId>,
        inspector: Option<&InspectorElementId>,
        bounds: Bounds<Pixels>,
        layout: &mut Self::RequestLayoutState,
        prepaint: &mut Self::PrepaintState,
        window: &mut Window,
        cx: &mut App,
    ) {
        self.inner
            .paint(id, inspector, bounds, layout, prepaint, window, cx)
    }

    fn a11y_role(&self) -> Option<Role> {
        self.inner.a11y_role()
    }

    fn write_a11y_info(&self, node: &mut accesskit::Node) {
        self.inner.write_a11y_info(node);
        if self.disabled {
            node.set_disabled();
        }
    }

    fn a11y_synthetic_children(
        &mut self,
        prepaint: &mut Self::PrepaintState,
        builder: &mut A11ySubtreeBuilder,
    ) {
        self.inner.a11y_synthetic_children(prepaint, builder);
    }
}

#[cfg(test)]
mod tests {
    use gpui_kit::prelude::*;
    use gpui_kit::{Role, div};

    use super::*;

    /// The node `element` writes, as the accessibility tree gets it.
    fn node_of(element: impl IntoElement) -> accesskit::Node {
        let element = element.into_element();
        let mut node = accesskit::Node::new(element.a11y_role().unwrap_or(Role::Unknown));
        element.write_a11y_info(&mut node);
        node
    }

    #[test]
    fn a_greyed_row_says_it_is_disabled_and_keeps_its_name() {
        let row = |disabled| {
            div()
                .id("row")
                .role(Role::MenuItem)
                .aria_label("New Folder")
                .a11y_disabled(disabled)
        };
        let greyed = node_of(row(true));
        assert!(greyed.is_disabled());
        assert_eq!(greyed.role(), Role::MenuItem);
        assert_eq!(greyed.label(), Some("New Folder"));
        assert!(!node_of(row(false)).is_disabled());
    }
}
