//! Refuses HTML whose parsed tree would be far larger than its source.
//!
//! The HTML parsing algorithm re-opens every unclosed formatting element
//! (`<b>`, `<font>`, …) inside each new block, so N unclosed tags followed by M
//! paragraphs make N x M elements: 16 KB of markup took over 400 MB, and 64 KB
//! would take several gigabytes. html5ever, ammonia and scraper set no limit.
//!
//! Time grows the same way without the tree growing: each new tag may walk
//! every element still open, so 64,000 nested quotes took twelve seconds. The
//! sink counts those steps as well.
//!
//! [`fragment`] and [`document`] parse the source once with the same parser
//! into a sink that keeps no tree and only counts, and stop at a budget. Using
//! the parser itself, not a scan for tags, leaves no input that the guard and
//! the real parse read differently.

use std::borrow::Cow;
use std::cell::Cell;
use std::panic::{catch_unwind, resume_unwind, AssertUnwindSafe};
use std::rc::Rc;

use html5ever::interface::{
    Attribute, ElementFlags, ExpandedName, NodeOrText, QuirksMode, TreeSink,
};
use html5ever::tendril::{StrTendril, TendrilSink};
use html5ever::{local_name, ns, QualName};
use html5ever::{parse_document, parse_fragment, ParseOpts};

/// Elements any document may have, however short.
const BASE_NODES: usize = 5_000;
/// No document may have more, however long: about 50 MB of tree.
const MAX_NODES: usize = 200_000;
/// Attribute bytes any document may have beyond twice its own length.
const BASE_ATTR_BYTES: usize = 64 * 1024;

/// Attributes `<html>` and `<body>` may gain from being repeated. Ammonia lists
/// all of them again for every repetition.
const MAX_ADDED_ATTRS: usize = 500;
/// Steps along the open elements any document may cost, and how many more for
/// each byte. Ordinary markup needs under ten a byte.
const BASE_STEPS: usize = 1_000_000;
const STEPS_PER_BYTE: usize = 40;

/// Thrown through the parser to stop it: a sink cannot refuse a node.
struct OverBudget;

struct Node {
    name: QualName,
    mathml_integration_point: bool,
}

struct CountingSink {
    nodes_left: Cell<usize>,
    attr_bytes_left: Cell<usize>,
    added_attrs_left: Cell<usize>,
    steps_left: Cell<usize>,
}

impl CountingSink {
    fn new(source_len: usize) -> Self {
        CountingSink {
            nodes_left: Cell::new((BASE_NODES + source_len / 2).min(MAX_NODES)),
            attr_bytes_left: Cell::new(BASE_ATTR_BYTES + source_len.saturating_mul(2)),
            added_attrs_left: Cell::new(MAX_ADDED_ATTRS),
            steps_left: Cell::new(BASE_STEPS + source_len.saturating_mul(STEPS_PER_BYTE)),
        }
    }

    fn spend(budget: &Cell<usize>, amount: usize) {
        match budget.get().checked_sub(amount) {
            Some(left) => budget.set(left),
            // Not `panic!`: that would run the panic hook and print.
            None => resume_unwind(Box::new(OverBudget)),
        }
    }

    fn node(&self, name: QualName, mathml_integration_point: bool) -> Rc<Node> {
        Self::spend(&self.nodes_left, 1);
        Rc::new(Node {
            name,
            mathml_integration_point,
        })
    }

    fn unnamed(&self) -> Rc<Node> {
        self.node(QualName::new(None, ns!(), local_name!("")), false)
    }
}

impl TreeSink for CountingSink {
    type Handle = Rc<Node>;
    type Output = ();
    type ElemName<'a> = ExpandedName<'a>;

    fn finish(self) {}
    fn parse_error(&self, _msg: Cow<'static, str>) {}

    fn get_document(&self) -> Rc<Node> {
        self.unnamed()
    }

    fn elem_name<'a>(&'a self, target: &'a Rc<Node>) -> ExpandedName<'a> {
        Self::spend(&self.steps_left, 1);
        target.name.expanded()
    }

    fn create_element(
        &self,
        name: QualName,
        attrs: Vec<Attribute>,
        flags: ElementFlags,
    ) -> Rc<Node> {
        let bytes = attrs
            .iter()
            .map(|a| a.name.local.len() + a.value.len())
            .sum();
        Self::spend(&self.attr_bytes_left, bytes);
        self.node(name, flags.mathml_annotation_xml_integration_point)
    }

    fn create_comment(&self, _text: StrTendril) -> Rc<Node> {
        self.unnamed()
    }

    fn create_pi(&self, _target: StrTendril, _data: StrTendril) -> Rc<Node> {
        self.unnamed()
    }

    fn append(&self, _parent: &Rc<Node>, _child: NodeOrText<Rc<Node>>) {}

    fn append_based_on_parent_node(
        &self,
        _element: &Rc<Node>,
        _prev_element: &Rc<Node>,
        _child: NodeOrText<Rc<Node>>,
    ) {
    }

    fn append_doctype_to_document(&self, _: StrTendril, _: StrTendril, _: StrTendril) {}

    fn get_template_contents(&self, _target: &Rc<Node>) -> Rc<Node> {
        self.unnamed()
    }

    fn same_node(&self, x: &Rc<Node>, y: &Rc<Node>) -> bool {
        Self::spend(&self.steps_left, 1);
        Rc::ptr_eq(x, y)
    }

    fn set_quirks_mode(&self, _mode: QuirksMode) {}
    fn append_before_sibling(&self, _sibling: &Rc<Node>, _new_node: NodeOrText<Rc<Node>>) {}
    fn add_attrs_if_missing(&self, _target: &Rc<Node>, attrs: Vec<Attribute>) {
        Self::spend(&self.added_attrs_left, attrs.len());
    }
    fn remove_from_parent(&self, _target: &Rc<Node>) {}
    fn reparent_children(&self, _node: &Rc<Node>, _new_parent: &Rc<Node>) {}

    fn is_mathml_annotation_xml_integration_point(&self, node: &Rc<Node>) -> bool {
        node.mathml_integration_point
    }
}

fn completes(parse: impl FnOnce()) -> bool {
    match catch_unwind(AssertUnwindSafe(parse)) {
        Ok(()) => true,
        Err(payload) if payload.is::<OverBudget>() => false,
        Err(payload) => resume_unwind(payload),
    }
}

/// Whether `html`, parsed as a fragment, stays within the budget.
pub fn fragment(html: &str) -> bool {
    completes(|| {
        parse_fragment(
            CountingSink::new(html.len()),
            ParseOpts::default(),
            QualName::new(None, ns!(html), local_name!("div")),
            Vec::new(),
            false,
        )
        .one(html)
    })
}

/// Whether `html`, parsed as a whole document, stays within the budget.
pub fn document(html: &str) -> bool {
    completes(|| parse_document(CountingSink::new(html.len()), ParseOpts::default()).one(html))
}

#[cfg(test)]
mod tests {
    use super::*;

    fn bomb(tags: usize, paragraphs: usize) -> String {
        let open: String = (0..tags).map(|i| format!("<b a{i}>")).collect();
        format!("<p>{open}{}", "<p>x".repeat(paragraphs))
    }

    #[test]
    fn refuses_unclosed_formatting_multiplied_by_paragraphs() {
        assert!(!fragment(&bomb(1_000, 1_000)));
        assert!(!document(&bomb(1_000, 1_000)));
        // The largest body a post may have.
        assert!(!fragment(&bomb(4_000, 8_000)));
    }

    #[test]
    fn refuses_a_long_attribute_copied_into_every_paragraph() {
        let html = format!(
            "<p><a href=\"{}\">{}",
            "x".repeat(30_000),
            "<p>x".repeat(4_000)
        );
        assert!(!fragment(&html));
    }

    #[test]
    fn refuses_a_bomb_hidden_behind_markup_a_tag_scan_misreads() {
        let bomb = bomb(1_000, 1_000);
        assert!(!fragment(&format!("<script><!--</script>{bomb}")));
        assert!(!fragment(&format!("<svg><style>{bomb}")));
        assert!(!fragment(&format!("<!--></b>-->{bomb}")));
    }

    #[test]
    fn refuses_deep_nesting_that_every_new_tag_walks() {
        assert!(!fragment(&"<blockquote>\n".repeat(64_000)));
        assert!(!fragment(&"<ul><li>".repeat(8_000)));
        assert!(!document(&"<ul><li>".repeat(32_000)));
        // Closing tags that match nothing walk the open elements too.
        assert!(!fragment(&format!(
            "{}{}",
            "<span>".repeat(8_000),
            "</x>".repeat(8_000)
        )));
    }

    #[test]
    fn refuses_a_root_element_repeated_with_new_attributes() {
        let html: String = (0..5_000).map(|i| format!("<html {i}>")).collect();
        assert!(!fragment(&html));
        assert!(!document(&html));
    }

    #[test]
    fn allows_nesting_deeper_than_anyone_writes() {
        let quotes = format!(
            "{}x{}",
            "<blockquote>".repeat(200),
            "</blockquote>".repeat(200)
        );
        assert!(fragment(&quotes.repeat(10)));
        assert!(fragment(&"<ul><li>".repeat(300)));
        assert!(document(
            "<html lang=en><body class=a><html dir=ltr><body id=b>x"
        ));
    }

    #[test]
    fn allows_long_ordinary_markup() {
        let post = "<p>Some <b>bold</b>, <code>code</code> and <a href=\"https://example.org/a\">a link</a>.</p>";
        assert!(fragment(&post.repeat(700)));
        assert!(document(&post.repeat(2_500)));
        assert!(fragment(&"<p>".repeat(9_000)));
        assert!(fragment(&"<ul><li><i>x</i></li></ul>".repeat(2_500)));
        assert!(fragment("<table><tr><td>a<td>b<tr><td>c</table>"));
        assert!(fragment(""));
    }

    #[test]
    fn allows_a_page_that_forgets_to_close_a_few_tags() {
        assert!(fragment(&bomb(10, 300)));
    }
}
