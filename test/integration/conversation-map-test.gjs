import { tracked } from "@glimmer/tracking";
import {
  click,
  find,
  focus,
  render,
  settled,
  triggerEvent,
  triggerKeyEvent,
  waitFor,
  waitUntil,
} from "@ember/test-helpers";
import { module, test } from "qunit";
import sinon from "sinon";
import DiscourseURL from "discourse/lib/url";
import Topic from "discourse/models/topic";
import { setupRenderingTest } from "discourse/tests/helpers/component-test";
import ConversationMap from "../../discourse/components/conversation-map.gjs";
import {
  mapSession,
  resetMapSessionForUrl,
} from "../../discourse/lib/conversation-map-session.js";
import PreviewLoader from "../../discourse/lib/preview-loader.js";

class StreamFixture {
  @tracked streamFilters = {};
  stream = [101, 105, 109];
  posts = [
    { id: 101, post_number: 1, cooked: "<p>Opening</p>", username: "sam" },
    { id: 105, post_number: 4, cooked: "<p>Middle</p>", username: "alex" },
    { id: 109, post_number: 9, cooked: "<p>Last</p>", username: "sam" },
  ];
}

function makeTopic() {
  return {
    id: 123,
    current_post_number: 1,
    bookmarks: [],
    accepted_answers: [],
    postStream: new StreamFixture(),
    urlForPostNumber(number) {
      return `/t/test/123/${number}`;
    },
  };
}

module("Integration | Component | ConversationMap", function (hooks) {
  setupRenderingTest(hooks);
  let originalMinimum;
  let originalSample;
  hooks.beforeEach(function () {
    originalMinimum = settings.minimum_posts;
    originalSample = settings.sample_posts;
    settings.minimum_posts = 2;
    settings.sample_posts = 0;
  });
  hooks.afterEach(function () {
    settings.minimum_posts = originalMinimum;
    settings.sample_posts = originalSample;
  });

  test("held Enter opens a preview without navigating while arrow keys still repeat", async function (assert) {
    const model = makeTopic();
    resetMapSessionForUrl("/latest");
    const jump = sinon.stub(DiscourseURL, "jumpToPost");
    const url = sinon.stub(DiscourseURL, "replaceState");
    try {
      await render(
        <template>
          <div class="timeline-container">
            <div class="timeline-scrollarea"><div
                class="timeline-scroller"
              >Native timeline</div></div>
            <ConversationMap @topic={{model}} />
          </div>
        </template>
      );
      await waitFor(".conversation-map__track");
      await focus(".conversation-map__track");
      await triggerKeyEvent(".conversation-map__track", "keydown", "Enter");
      await waitFor(".conversation-map__byline");
      for (let repeat = 0; repeat < 3; repeat++) {
        await triggerKeyEvent(".conversation-map__track", "keydown", "Enter", {
          repeat: true,
        });
      }
      assert.dom(".conversation-map__preview").exists("the preview stays open");
      assert.dom(".conversation-map__track").isFocused();
      assert
        .dom(".conversation-map-return")
        .doesNotExist("no detour is created");
      assert.false(jump.called, "holding Enter never navigates");
      assert.false(url.called, "holding Enter does not change the URL");

      await triggerKeyEvent(".conversation-map__track", "keydown", "ArrowDown");
      await triggerKeyEvent(
        ".conversation-map__track",
        "keydown",
        "ArrowDown",
        {
          repeat: true,
        }
      );
      assert.dom(".conversation-map__track").hasAttribute("aria-valuenow", "3");
      await waitUntil(() =>
        find(".conversation-map__byline")?.textContent.includes("#9")
      );
      await triggerKeyEvent(".conversation-map__track", "keydown", "Enter");
      await waitUntil(() => jump.calledOnce);
      assert.true(
        jump.calledOnceWith(9),
        "a separate Enter activates the selection"
      );
      assert.true(url.calledOnce, "explicit activation updates the URL");
    } finally {
      jump.restore();
      url.restore();
      resetMapSessionForUrl("/latest");
    }
  });

  test("scrub motion uses the visible rail without stationary layout feedback", async function (assert) {
    const model = makeTopic();
    let top = 100;
    const jump = sinon.stub(DiscourseURL, "jumpToPost").callsFake(() => {
      top = 40;
    });
    const url = sinon.stub(DiscourseURL, "replaceState");
    const stubs = [];
    try {
      await render(
        <template>
          <div class="timeline-container">
            <div class="timeline-scrollarea"><div
                class="timeline-scroller"
              >Native timeline</div></div>
            <ConversationMap @topic={{model}} />
          </div>
        </template>
      );
      await waitFor(".conversation-map__track");
      const track = find(".conversation-map__track");
      // The rendering test supplies geometry and capture; the VM scenario
      // separately exercises native pointer capture and real timeline movement.
      stubs.push(
        sinon.stub(track, "getBoundingClientRect").callsFake(() => ({
          top,
          height: 200,
        })),
        sinon.stub(track, "setPointerCapture"),
        sinon.stub(track, "releasePointerCapture"),
        sinon.stub(track, "hasPointerCapture").returns(true)
      );
      const pointer = (type, clientY) =>
        triggerEvent(track, type, {
          pointerId: 7,
          pointerType: "mouse",
          button: 0,
          clientY,
        });
      await pointer("pointerdown", 170);
      await waitUntil(() => jump.calledOnce);
      assert.dom(track).hasAttribute("aria-valuenow", "2");
      assert.strictEqual(top, 40, "navigation moved the rendered rail");
      await pointer("pointermove", 170);
      assert
        .dom(track)
        .hasAttribute(
          "aria-valuenow",
          "2",
          "stationary motion cannot remap after layout"
        );
      await pointer("pointermove", 239);
      await waitUntil(() => track.getAttribute("aria-valuenow") === "3");
      await pointer("pointerup", 239);
      assert
        .dom(track)
        .hasAttribute(
          "aria-valuenow",
          "3",
          "new motion reaches the visible bottom"
        );
      assert
        .dom(document.body)
        .doesNotHaveClass("is-conversation-map-scrubbing");

      await pointer("pointerdown", 100);
      assert.dom(track).hasAttribute("aria-valuenow", "2");
      await pointer("pointerup", 41);
      assert
        .dom(track)
        .hasAttribute(
          "aria-valuenow",
          "1",
          "a new release coordinate is processed before clearing capture"
        );

      await pointer("pointerdown", 100);
      await pointer("pointercancel", 100);
      assert
        .dom(document.body)
        .doesNotHaveClass("is-conversation-map-scrubbing");
      top = 200;
      await pointer("pointerdown", 100);
      assert
        .dom(track)
        .hasAttribute(
          "aria-valuenow",
          "1",
          "a fresh gesture does not reuse the last gesture's mapping"
        );
      await pointer("pointerup", 100);
    } finally {
      stubs.forEach((stub) => stub.restore());
      jump.restore();
      url.restore();
    }
  });

  for (const hideDuring of ["resize", "motion", "stationary release"]) {
    test(`a hidden rail cancels scrubbing during ${hideDuring}`, async function (assert) {
      const model = makeTopic();
      let height = 200;
      const jump = sinon.stub(DiscourseURL, "jumpToPost");
      const url = sinon.stub(DiscourseURL, "replaceState");
      const stubs = [];
      try {
        await render(
          <template>
            <div class="timeline-container">
              <div class="timeline-scrollarea"><div
                  class="timeline-scroller"
                >Native timeline</div></div>
              <ConversationMap @topic={{model}} />
            </div>
          </template>
        );
        await waitFor(".conversation-map__track");
        const track = find(".conversation-map__track");
        stubs.push(
          sinon.stub(track, "getBoundingClientRect").callsFake(() => ({
            top: height ? 100 : 0,
            height,
          })),
          sinon.stub(track, "setPointerCapture"),
          sinon.stub(track, "releasePointerCapture"),
          sinon.stub(track, "hasPointerCapture").returns(true)
        );
        const pointer = (type, clientY) =>
          triggerEvent(track, type, {
            pointerId: 7,
            pointerType: "mouse",
            button: 0,
            clientY,
          });
        await pointer("pointerdown", 170);
        await waitUntil(() => jump.calledOnce);
        assert.dom(track).hasAttribute("aria-valuenow", "2");
        jump.resetHistory();
        url.resetHistory();
        height = 0;
        if (hideDuring === "resize") {
          await triggerEvent(window, "resize");
          // Showing the rail again cannot revive the cancelled gesture.
          height = 200;
          await pointer("pointermove", 299);
          await pointer("pointerup", 299);
        } else if (hideDuring === "motion") {
          await pointer("pointermove", 175);
          await pointer("pointerup", 175);
        } else {
          await pointer("pointerup", 170);
        }
        await settled();
        assert.dom(track).hasAttribute("aria-valuenow", "2");
        assert.false(jump.called, "hidden gestures do not navigate");
        assert.false(url.called, "hidden gestures do not update the URL");
        assert
          .dom(document.body)
          .doesNotHaveClass("is-conversation-map-scrubbing");
        height = 200;
        await pointer("pointerdown", 299);
        await waitUntil(() => jump.calledOnce);
        assert.dom(track).hasAttribute("aria-valuenow", "3");
        await pointer("pointerup", 299);
      } finally {
        stubs.forEach((stub) => stub.restore());
        jump.restore();
        url.restore();
      }
    });
  }

  test("hiding the rail cancels navigation queued behind an in-flight scrub", async function (assert) {
    const model = makeTopic();
    let height = 200;
    let finish;
    const pending = new Promise((resolve) => {
      finish = resolve;
    });
    const transform = sinon
      .stub(Topic, "applyTransformations")
      .returns(pending);
    const jump = sinon.stub(DiscourseURL, "jumpToPost");
    const url = sinon.stub(DiscourseURL, "replaceState");
    const stubs = [];
    try {
      await render(
        <template>
          <div class="timeline-container">
            <div class="timeline-scrollarea"><div
                class="timeline-scroller"
              >Native timeline</div></div>
            <ConversationMap @topic={{model}} />
          </div>
        </template>
      );
      await waitFor(".conversation-map__track");
      const track = find(".conversation-map__track");
      stubs.push(
        sinon.stub(track, "getBoundingClientRect").callsFake(() => ({
          top: height ? 100 : 0,
          height,
        })),
        sinon.stub(track, "setPointerCapture"),
        sinon.stub(track, "releasePointerCapture"),
        sinon.stub(track, "hasPointerCapture").returns(true)
      );
      const pointer = (type, clientY) =>
        triggerEvent(track, type, {
          pointerId: 7,
          pointerType: "mouse",
          button: 0,
          clientY,
        });
      await pointer("pointerdown", 170);
      await waitUntil(() => transform.calledOnce);
      assert.true(jump.calledOnceWith(4), "the first scrub is still in flight");
      await pointer("pointermove", 299);
      await waitUntil(() => track.getAttribute("aria-valuenow") === "3");
      assert.strictEqual(jump.callCount, 1, "the next navigation is queued");
      height = 0;
      await triggerEvent(window, "resize");
      await pointer("pointerup", 299);
      finish();
      await pending;
      await settled();
      assert.strictEqual(
        jump.callCount,
        1,
        "the queued jump cannot commit late"
      );
      assert.strictEqual(url.callCount, 1, "the queued URL cannot commit late");
      assert.strictEqual(
        transform.callCount,
        1,
        "no second navigation runs after the first completes"
      );
    } finally {
      finish();
      stubs.forEach((stub) => stub.restore());
      transform.restore();
      jump.restore();
      url.restore();
    }
  });

  test("a failed preview request preserves a post cached by native scrolling", async function (assert) {
    const model = makeTopic();
    const last = model.postStream.posts.pop();
    let reject;
    const load = sinon.stub(PreviewLoader.prototype, "load").callsFake(
      () =>
        new Promise((_resolve, no) => {
          reject = no;
        })
    );
    try {
      await render(
        <template>
          <div class="timeline-container">
            <div class="timeline-scrollarea"><div
                class="timeline-scroller"
              >Native timeline</div></div>
            <ConversationMap @topic={{model}} />
          </div>
        </template>
      );
      await waitFor(".conversation-map__track");
      await triggerKeyEvent(".conversation-map__track", "keydown", "Enter");
      await triggerKeyEvent(".conversation-map__track", "keydown", "End");
      await waitUntil(() => load.calledOnce);
      assert.dom(".conversation-map__status").includesText("Loading preview");
      model.postStream.posts.push(last);
      this.owner
        .lookup("service:app-events")
        .trigger("topic:current-post-scrolled", { postIndex: 3 });
      await new Promise((resolve) =>
        requestAnimationFrame(() => requestAnimationFrame(resolve))
      );
      reject(new Error("Synthetic redundant preview failure"));
      await waitFor(".conversation-map__byline");
      assert
        .dom(".conversation-map__byline")
        .includesText(
          "#9",
          "same selection renders the independently cached post"
        );
      assert
        .dom(".conversation-map__status")
        .doesNotExist("redundant failure does not hide cached content");
      assert.strictEqual(
        load.callCount,
        1,
        "no reselection or second request was needed"
      );
    } finally {
      load.restore();
    }
  });

  test("native scrolling recovers an already failed preview without reselection", async function (assert) {
    for (const mobile of [false, true]) {
      resetMapSessionForUrl("/latest");
      const model = makeTopic();
      const last = model.postStream.posts.pop();
      let reject;
      const load = sinon.stub(PreviewLoader.prototype, "load").callsFake(
        () =>
          new Promise((_resolve, no) => {
            reject = no;
          })
      );
      try {
        await render(
          <template>
            <div class="timeline-container">
              <div class="timeline-scrollarea"><div
                  class="timeline-scroller"
                >Native timeline</div></div>
              <div class="topic-navigation"><ConversationMap
                  @active={{mobile}}
                  @mobile={{mobile}}
                  @topic={{model}}
                /></div>
            </div>
          </template>
        );
        const track = ".conversation-map__track";
        await waitFor(track);
        if (!mobile) {
          await triggerKeyEvent(track, "keydown", "Enter");
        }
        await triggerKeyEvent(track, "keydown", "End");
        await waitUntil(() => load.calledOnce);
        reject(new Error("Synthetic preview failure before native load"));
        await waitFor("p.conversation-map__status");
        assert
          .dom("p.conversation-map__status")
          .includesText("preview is unavailable");
        // A changed, unrelated post cannot hide the selected post's failure.
        model.postStream.posts[0].cooked = "<p>Updated opening</p>";
        this.owner
          .lookup("service:app-events")
          .trigger("topic:current-post-scrolled", { postIndex: 1 });
        await new Promise((resolve) =>
          requestAnimationFrame(() => requestAnimationFrame(resolve))
        );
        assert
          .dom("p.conversation-map__status")
          .includesText("preview is unavailable");
        model.postStream.posts.push(last);
        this.owner
          .lookup("service:app-events")
          .trigger("topic:current-post-scrolled", { postIndex: 3 });
        await waitFor(".conversation-map__byline");
        assert.dom(".conversation-map__byline").includesText("#9");
        assert.dom(".conversation-map__excerpt").hasText("Last");
        assert.dom(".conversation-map__status").doesNotExist();
        assert.dom(track).hasAttribute("aria-valuenow", "3");
        if (mobile) {
          assert
            .dom(".conversation-map-sheet__open")
            .isNotDisabled()
            .hasText("Open post");
        }
        assert.strictEqual(
          load.callCount,
          1,
          "no reselection or second request was needed"
        );
      } finally {
        load.restore();
      }
    }
  });

  test("the vertical slider exposes its preview relationship and closes accessibly", async function (assert) {
    const model = makeTopic();
    await render(
      <template>
        <div class="timeline-container">
          <div class="timeline-scrollarea"><div class="timeline-scroller">Native
              timeline</div></div>
          <ConversationMap @topic={{model}} />
        </div>
      </template>
    );
    await waitFor(".conversation-map__track");
    await triggerKeyEvent(".conversation-map__track", "keydown", "Enter");
    assert
      .dom(".conversation-map__track")
      .hasAttribute(
        "aria-orientation",
        "vertical",
        "the orientation is explicit"
      );
    const id = find(".conversation-map__preview").id;
    assert
      .dom(".conversation-map__track")
      .hasAttribute(
        "aria-controls",
        id,
        "the preview is associated with the slider"
      );
    await focus(".conversation-map__close");
    await click(".conversation-map__close");
    assert
      .dom(".conversation-map__preview")
      .doesNotExist("explicit close dismisses the preview");
    assert
      .dom(".conversation-map__track")
      .isFocused("focus returns to the surviving track");
  });

  test("outside primary pointers dismiss a pinned preview without stealing focus", async function (assert) {
    const model = makeTopic();
    await render(
      <template>
        <button class="outside-control" type="button">Outside</button>
        <div class="timeline-container">
          <div class="timeline-scrollarea">
            <div class="timeline-scroller">Native timeline</div>
            <button class="timeline-neighbor" type="button">Timeline</button>
          </div>
          <ConversationMap @topic={{model}} />
        </div>
      </template>
    );
    await waitFor(".conversation-map__track");
    await triggerKeyEvent(".conversation-map__track", "keydown", "Enter");
    await focus(".conversation-map__close");
    const trackFocus = sinon.spy(find(".conversation-map__track"), "focus");
    try {
      await triggerEvent(".timeline-neighbor", "pointerdown", { button: 0 });
      assert
        .dom(".conversation-map__preview")
        .exists("the timeline safe region stays open");
      await triggerEvent(".outside-control", "pointerdown", { button: 2 });
      assert
        .dom(".conversation-map__preview")
        .exists("secondary pointers do not dismiss");
      await triggerEvent(".outside-control", "pointerdown", { button: 0 });
      assert
        .dom(".conversation-map__preview")
        .doesNotExist("primary outside pointer dismisses");
      assert.false(
        trackFocus.called,
        "outside dismissal does not focus the slider"
      );
      await focus(".outside-control");
      await click(".outside-control");
      assert
        .dom(".outside-control")
        .isFocused("the outside control keeps native focus");
      await triggerKeyEvent(".conversation-map__track", "keydown", "Enter");
      assert
        .dom(".conversation-map__preview")
        .exists("a dismissed preview can reopen");
      await triggerKeyEvent(".conversation-map__track", "keydown", "Escape");
      assert
        .dom(".conversation-map__preview")
        .doesNotExist("ordinary Escape still dismisses");
    } finally {
      trackFocus.restore();
    }
  });

  test("desktop preview height follows its viewport offset and stops measuring on close", async function (assert) {
    const model = makeTopic();
    await render(
      <template>
        <div class="timeline-container">
          <div class="timeline-scrollarea"><div class="timeline-scroller">Native
              timeline</div></div>
          <ConversationMap @topic={{model}} />
        </div>
      </template>
    );
    await waitFor(".conversation-map__track");
    await triggerKeyEvent(".conversation-map__track", "keydown", "Enter");
    const preview = find(".conversation-map__preview");
    let top = 120;
    const rect = sinon
      .stub(preview, "getBoundingClientRect")
      .callsFake(() => ({ top }));
    const frames = () =>
      new Promise((resolve) =>
        requestAnimationFrame(() => requestAnimationFrame(resolve))
      );
    try {
      window.dispatchEvent(new Event("resize"));
      await frames();
      assert.strictEqual(
        preview.style.getPropertyValue("--map-preview-available-height"),
        `${Math.max(0, window.innerHeight - top - 8)}px`,
        "available space accounts for the actual top and an edge gap"
      );
      top = 160;
      window.dispatchEvent(new Event("scroll"));
      await frames();
      assert.strictEqual(
        preview.style.getPropertyValue("--map-preview-available-height"),
        `${Math.max(0, window.innerHeight - top - 8)}px`,
        "scroll updates the viewport constraint"
      );
      await click(".conversation-map__close");
      const calls = rect.callCount;
      window.dispatchEvent(new Event("resize"));
      window.dispatchEvent(new Event("scroll"));
      await frames();
      assert.strictEqual(
        rect.callCount,
        calls,
        "dismissal cancels observers and listeners"
      );
      assert.dom(".conversation-map__track").isFocused();
    } finally {
      rect.restore();
    }
  });

  test("desktop Return reserves its own row outside core footer controls", async function (assert) {
    const topic = makeTopic();
    resetMapSessionForUrl("/latest");
    mapSession(topic.id).anchor = { number: 1 };
    const jump = sinon.stub(DiscourseURL, "jumpToPost");
    const url = sinon.stub(DiscourseURL, "replaceState");
    try {
      await render(
        <template>
          <div class="timeline-container">
            <div class="topic-timeline">
              <div class="timeline-scrollarea-wrapper">
                <div class="timeline-scrollarea"><div
                    class="timeline-scroller"
                  >Native timeline</div></div>
                <div class="timeline-date-wrapper">Today</div>
              </div>
              <div class="timeline-footer-controls">
                <button class="native-control" type="button">Native</button>
                <ConversationMap @topic={{topic}} />
              </div>
            </div>
          </div>
        </template>
      );
      await waitFor(".conversation-map-return-row");
      assert
        .dom(
          ".timeline-scrollarea-wrapper > .conversation-map-return-row > button"
        )
        .hasClass(
          "conversation-map-return",
          "Return belongs to the normal-flow wrapper"
        );
      assert
        .dom(".timeline-footer-controls .conversation-map-return")
        .doesNotExist(
          "the absolute footer cannot paint Return over topic actions"
        );
      assert.dom(".native-control").exists("core controls are left in place");
      await focus(".conversation-map-return");
      await click(".conversation-map-return");
      await waitFor(".conversation-map-return-row", { count: 0 });
      assert
        .dom(".conversation-map__track")
        .isFocused("Return keeps focus restoration");
      assert
        .dom(".native-control")
        .exists("clearing the anchor preserves core controls");
    } finally {
      jump.restore();
      url.restore();
    }
  });

  test("desktop Return restores focus only when it owns focus", async function (assert) {
    const topic = makeTopic();
    const jump = sinon.stub(DiscourseURL, "jumpToPost");
    const url = sinon.stub(DiscourseURL, "replaceState");
    try {
      for (const mode of ["owned", "unowned", "moved"]) {
        const ownsFocus = mode !== "unowned";
        jump.resetBehavior();
        if (mode === "moved") {
          jump.callsFake(() => find(".other-control").focus());
        }
        resetMapSessionForUrl("/latest");
        mapSession(topic.id).anchor = { number: 1 };
        await render(
          <template>
            <div class="timeline-container">
              <div class="timeline-scrollarea"><div
                  class="timeline-scroller"
                >Native timeline</div></div>
              <button class="other-control" type="button">Other</button>
              <ConversationMap @topic={{topic}} />
            </div>
          </template>
        );
        await waitFor(".conversation-map__track");
        await waitFor(".conversation-map-return");
        const focused = ownsFocus
          ? ".conversation-map-return"
          : ".other-control";
        find(focused).focus();
        // The unowned case does not focus the button; the moved case shifts
        // focus in the navigation stub before asynchronous completion.
        find(".conversation-map-return").click();
        await waitFor(".conversation-map-return", { count: 0 });
        if (mode === "owned") {
          await waitUntil(
            () => find(".conversation-map__track") === document.activeElement
          );
        } else {
          await new Promise(requestAnimationFrame);
        }
        assert
          .dom(mode === "owned" ? ".conversation-map__track" : ".other-control")
          .isFocused();
      }
    } finally {
      jump.restore();
      url.restore();
    }
  });

  test("failed or cancelled Return cannot restore focus in another topic", async function (assert) {
    const jump = sinon.stub(DiscourseURL, "jumpToPost");
    const url = sinon.stub(DiscourseURL, "replaceState");
    const transform = sinon.stub(Topic, "applyTransformations");
    try {
      for (const outcome of ["failure", "cancelled"]) {
        resetMapSessionForUrl("/latest");
        jump.resetHistory();
        const current = tracked(makeTopic());
        mapSession(current.value.id).anchor = { number: 1 };
        let resolve, reject;
        transform.returns(
          new Promise((yes, no) => {
            resolve = yes;
            reject = no;
          })
        );
        await render(
          <template>
            <div class="timeline-container">
              <div class="timeline-scrollarea"><div
                  class="timeline-scroller"
                >Native timeline</div></div>
              <ConversationMap @topic={{current.value}} />
            </div>
          </template>
        );
        await waitFor(".conversation-map__track");
        await waitFor(".conversation-map-return");
        const button = find(".conversation-map-return");
        button.focus();
        button.click();
        await waitUntil(() => jump.calledOnce);
        if (outcome === "failure") {
          reject(new Error("Synthetic navigation failure"));
          await waitFor("p.conversation-map__status");
          assert
            .dom(".conversation-map-return")
            .isFocused("failed navigation does not transfer focus");
          assert
            .dom(".conversation-map-return")
            .exists("failed Return retains its anchor");
        }
        button.blur();
        assert.strictEqual(
          document.activeElement,
          document.body,
          "focus is unowned before switching topics"
        );
        const next = makeTopic();
        next.id = 124;
        current.value = next;
        await waitFor(".conversation-map-return", { count: 0 });
        if (outcome === "cancelled") {
          resolve();
        }
        await settled();
        await new Promise(requestAnimationFrame);
        assert.strictEqual(
          document.activeElement,
          document.body,
          "the old request cannot focus the new topic's track"
        );
      }
    } finally {
      jump.restore();
      url.restore();
      transform.restore();
    }
  });

  test("desktop failed navigation restores only its own preview for retry", async function (assert) {
    const jump = sinon.stub(DiscourseURL, "jumpToPost");
    const url = sinon.stub(DiscourseURL, "replaceState");
    const transform = sinon.stub(Topic, "applyTransformations");
    try {
      for (const mode of [
        "unchanged",
        "changed",
        "away-and-back",
        "dismissed",
      ]) {
        resetMapSessionForUrl("/latest");
        jump.resetHistory();
        const topic = makeTopic();
        let reject;
        transform.returns(new Promise((resolve, no) => (reject = no)));
        await render(
          <template>
            <div class="timeline-container">
              <div class="timeline-scrollarea"><div
                  class="timeline-scroller"
                >Native timeline</div></div>
              <ConversationMap @topic={{topic}} />
            </div>
          </template>
        );
        const track = ".conversation-map__track";
        await waitFor(track);
        await focus(track);
        await triggerKeyEvent(track, "keydown", "Enter");
        await triggerKeyEvent(track, "keydown", "End");
        await waitFor(".conversation-map__excerpt");
        await triggerKeyEvent(track, "keydown", "Enter");
        await waitUntil(() => jump.calledOnce);
        assert
          .dom(".conversation-map__preview")
          .doesNotExist("navigation closes desktop preview");
        if (mode === "dismissed") {
          await triggerKeyEvent(track, "keydown", "Escape");
        } else if (mode !== "unchanged") {
          await triggerKeyEvent(track, "keydown", "Home");
          if (mode === "away-and-back") {
            await triggerKeyEvent(track, "keydown", "End");
          }
        }
        reject(new Error("Synthetic delayed desktop navigation failure"));
        await settled();
        let heldCount = null;
        if (mode === "unchanged") {
          assert.dom(track).hasAttribute("aria-valuenow", "3");
          assert
            .dom("p.conversation-map__status")
            .hasText(
              "This post could not be opened. Try again or choose another position."
            );
          topic.postStream.posts[2].cooked =
            "<p>Native refreshed last post</p>";
          this.owner
            .lookup("service:app-events")
            .trigger("topic:current-post-scrolled", { postIndex: 3 });
          await new Promise((resolve) =>
            requestAnimationFrame(() => requestAnimationFrame(resolve))
          );
          assert
            .dom("p.conversation-map__status")
            .includesText(
              "This post could not be opened",
              "cache refresh must not erase navigation failure"
            );
          assert.dom(track).isFocused();
          await triggerKeyEvent(track, "keydown", "Enter", { repeat: true });
          heldCount = jump.callCount;
          transform.resolves();
          await triggerKeyEvent(track, "keydown", "Enter");
          await waitUntil(() => jump.calledTwice);

          await settled();
          assert
            .dom(".conversation-map__preview")
            .doesNotExist("successful retry stays closed");
        } else if (mode === "dismissed") {
          assert
            .dom(".conversation-map__preview")
            .doesNotExist("dismissal is not undone by failure");
        } else {
          assert
            .dom("p.conversation-map__status")
            .doesNotExist("old failure cannot replace a newer preview");
          assert
            .dom(".conversation-map__excerpt")
            .hasText(mode === "changed" ? "Opening" : "Last");
        }
        assert.strictEqual(
          heldCount,
          mode === "unchanged" ? 1 : null,
          "held Enter cannot retry"
        );
        assert.strictEqual(
          jump.callCount,
          mode === "unchanged" ? 2 : 1,
          "only a distinct retry navigates again"
        );
        assert.strictEqual(
          jump.lastCall.args[0],
          9,
          "navigation targets the selected destination"
        );
      }
    } finally {
      jump.restore();
      url.restore();
      transform.restore();
    }
  });

  test("navigation failures belong to the preview selection that started them", async function (assert) {
    const jump = sinon.stub(DiscourseURL, "jumpToPost");
    const url = sinon.stub(DiscourseURL, "replaceState");
    const transform = sinon.stub(Topic, "applyTransformations");
    try {
      for (const mode of ["unchanged", "changed", "away-and-back"]) {
        resetMapSessionForUrl("/latest");
        jump.resetHistory();
        const topic = makeTopic();
        let reject;
        transform.returns(new Promise((resolve, no) => (reject = no)));
        await render(
          <template>
            <div class="topic-navigation">
              <button id="topic-progress" type="button">Progress</button>
              <ConversationMap
                @active={{true}}
                @mobile={{true}}
                @topic={{topic}}
              />
            </div>
          </template>
        );
        await waitFor(".conversation-map-sheet[open]");
        const track = ".conversation-map-sheet .conversation-map__track";
        await triggerKeyEvent(track, "keydown", "End");
        find(".conversation-map-sheet__open").click();
        await waitUntil(() => jump.calledOnce);
        if (mode !== "unchanged") {
          await triggerKeyEvent(track, "keydown", "Home");
          if (mode === "away-and-back") {
            await triggerKeyEvent(track, "keydown", "End");
          }
        }
        reject(new Error("Synthetic delayed navigation failure"));
        await waitUntil(() => !find(".conversation-map-sheet .loading-icon"));
        await settled();
        if (mode === "unchanged") {
          assert
            .dom(".conversation-map-sheet p.conversation-map__status")
            .exists("current selection retains failure feedback");
          topic.postStream.posts[2].cooked =
            "<p>Native refreshed last post</p>";
          this.owner
            .lookup("service:app-events")
            .trigger("topic:current-post-scrolled", { postIndex: 3 });
          await new Promise((resolve) =>
            requestAnimationFrame(() => requestAnimationFrame(resolve))
          );
          assert
            .dom(".conversation-map-sheet p.conversation-map__status")
            .includesText(
              "This post could not be opened",
              "native cache refresh preserves navigation feedback"
            );
          assert.dom(".conversation-map-sheet__open").isNotDisabled();
          assert
            .dom(".conversation-map-sheet__open")
            .hasText("Retry opening post");
        } else {
          assert
            .dom(".conversation-map-sheet p.conversation-map__status")
            .doesNotExist("old failure cannot hide a newer selection");
          assert.dom(".conversation-map-sheet__open").isNotDisabled();
          assert
            .dom(".conversation-map-sheet .conversation-map__excerpt")
            .hasText(mode === "changed" ? "Opening" : "Last");
        }
      }
    } finally {
      jump.restore();
      url.restore();
      transform.restore();
    }
  });

  test("desktop landmarks are direct navigation controls", async function (assert) {
    const model = makeTopic();
    model.bookmarks = [
      { bookmarkable_id: 105, bookmarkable_type: "Post", post_number: 4 },
    ];
    const jump = sinon.stub(DiscourseURL, "jumpToPost");
    const url = sinon.stub(DiscourseURL, "replaceState");
    try {
      await render(
        <template>
          <div class="timeline-container">
            <div class="timeline-scrollarea"><div
                class="timeline-scroller"
              >Native timeline</div></div>
            <ConversationMap @topic={{model}} />
          </div>
        </template>
      );
      await waitFor(".conversation-map__landmark");

      assert
        .dom(".conversation-map__landmark")
        .hasTagName("button", "the marker exposes its action directly");
      assert
        .dom(".conversation-map__landmark")
        .hasAttribute(
          "aria-label",
          "Bookmarked, post #4",
          "the marker names its destination"
        );
      assert.false(
        find(".conversation-map__track").contains(
          find(".conversation-map__landmark")
        ),
        "the button is not nested inside the slider widget"
      );

      await click(".conversation-map__landmark");
      await waitUntil(() => jump.called);

      assert
        .dom(".conversation-map__track")
        .hasAttribute(
          "aria-valuenow",
          "2",
          "the clicked marker selects its post"
        );
      assert.true(jump.calledOnceWith(4), "the marker navigates to its post");
      assert.true(url.calledOnce, "the marker updates the topic URL");
    } finally {
      jump.restore();
      url.restore();
    }
  });

  test("direct landmark names identify each post without changing navigation", async function (assert) {
    const model = makeTopic();
    model.postStream.stream.push(113, 117);
    model.postStream.posts.push(
      { id: 113, post_number: 12, cooked: "<p>Assigned</p>", username: "alex" },
      { id: 117, post_number: 15, cooked: "<p>Answer</p>", username: "sam" }
    );
    model.bookmarks = [
      { bookmarkable_id: 105, bookmarkable_type: "Post", post_number: 4 },
      { bookmarkable_id: 109, bookmarkable_type: "Post", post_number: 9 },
    ];
    model.indirectly_assigned_to = { 113: { post_number: 12 } };
    model.accepted_answers = [{ id: 117, post_number: 15 }];
    const jump = sinon.stub(DiscourseURL, "jumpToPost");
    const url = sinon.stub(DiscourseURL, "replaceState");
    try {
      await render(
        <template>
          <div class="timeline-container">
            <div class="timeline-scrollarea"><div
                class="timeline-scroller"
              >Native timeline</div></div>
            <ConversationMap @topic={{model}} />
          </div>
        </template>
      );
      await waitFor(".conversation-map__landmark");
      const names = [
        "Bookmarked, post #4",
        "Bookmarked, post #9",
        "Assigned, post #12",
        "Accepted answer, post #15",
      ];
      assert.dom(".conversation-map__landmark").exists({ count: names.length });
      for (const [index, name] of names.entries()) {
        const selector = `.conversation-map__landmark:nth-child(${index + 1})`;
        assert
          .dom(selector)
          .hasAttribute("aria-label", name)
          .hasAttribute("title", name);
        await focus(selector);
        assert.dom(selector).isFocused();
        for (const key of ["Enter", " "]) {
          const event = new KeyboardEvent("keydown", {
            key,
            bubbles: true,
            cancelable: true,
          });
          assert.true(
            find(selector).dispatchEvent(event),
            `${name} leaves native ${key === " " ? "Space" : key} activation uncancelled`
          );
          assert.false(event.defaultPrevented);
        }
        await click(selector);
        await waitUntil(() => jump.callCount === index + 1);
        assert.strictEqual(
          jump.lastCall.args[0],
          [4, 9, 12, 15][index],
          "the name agrees with the actual route target"
        );
      }
      assert.strictEqual(url.callCount, names.length);
    } finally {
      jump.restore();
      url.restore();
    }
  });

  test("Escape from a direct landmark closes the map without taking slider keys", async function (assert) {
    const model = makeTopic();
    model.bookmarks = [
      { bookmarkable_id: 105, bookmarkable_type: "Post", post_number: 4 },
    ];
    const jump = sinon.stub(DiscourseURL, "jumpToPost");
    const url = sinon.stub(DiscourseURL, "replaceState");
    try {
      await render(
        <template>
          <div class="timeline-container">
            <div class="timeline-scrollarea"><div
                class="timeline-scroller"
              >Native timeline</div></div>
            <ConversationMap @topic={{model}} />
          </div>
        </template>
      );
      await waitFor(".conversation-map__landmark");
      await click(".conversation-map__landmark");
      await waitUntil(() => jump.called);
      await focus(".conversation-map__landmark");
      const value = find(".conversation-map__track").getAttribute(
        "aria-valuenow"
      );
      for (const key of ["ArrowDown", "ArrowUp", "Home", "End", "Enter", " "]) {
        await triggerKeyEvent(".conversation-map__landmark", "keydown", key);
        assert
          .dom(".conversation-map__track")
          .hasAttribute("aria-valuenow", value);
      }
      assert.dom(".conversation-map").hasClass("is-expanded");
      await triggerKeyEvent(".conversation-map__landmark", "keydown", "Escape");
      assert.dom(".conversation-map").doesNotHaveClass("is-expanded");
      assert.dom(".conversation-map__preview").doesNotExist();
      assert.dom(".conversation-map__track").isFocused();
    } finally {
      jump.restore();
      url.restore();
    }
  });

  test("the same desktop landmark can be activated after native scrolling", async function (assert) {
    const model = makeTopic();
    model.bookmarks = [
      { bookmarkable_id: 105, bookmarkable_type: "Post", post_number: 4 },
    ];
    const jump = sinon.stub(DiscourseURL, "jumpToPost");
    const url = sinon.stub(DiscourseURL, "replaceState");
    try {
      await render(
        <template>
          <div class="timeline-container">
            <div class="timeline-scrollarea"><div
                class="timeline-scroller"
              >Native timeline</div></div>
            <ConversationMap @topic={{model}} />
          </div>
        </template>
      );
      await waitFor(".conversation-map__landmark");
      await click(".conversation-map__landmark");
      await waitUntil(() => jump.calledOnce);

      model.current_post_number = 1;
      this.owner
        .lookup("service:app-events")
        .trigger("topic:current-post-scrolled", { postIndex: 1, percent: 0 });
      await settled();
      await click(".conversation-map__landmark");
      await waitUntil(() => jump.calledTwice);

      assert.deepEqual(
        jump.args.map(([number]) => number),
        [4, 4],
        "each explicit activation returns to the landmark destination"
      );
      assert.true(url.calledTwice, "both activations update the topic URL");
    } finally {
      jump.restore();
      url.restore();
    }
  });

  test("landmark focus survives a refreshed post snapshot", async function (assert) {
    const model = makeTopic();
    model.bookmarks = [
      { bookmarkable_id: 105, bookmarkable_type: "Post", post_number: 4 },
    ];
    await render(
      <template>
        <div class="timeline-container">
          <div class="timeline-scrollarea"><div class="timeline-scroller">Native
              timeline</div></div>
          <ConversationMap @topic={{model}} />
        </div>
      </template>
    );
    await waitFor(".conversation-map__track");
    await triggerKeyEvent(".conversation-map__track", "keydown", "Enter");
    await triggerKeyEvent(".conversation-map__track", "keydown", "ArrowDown");
    const landmark = find(".conversation-map__landmark");
    await focus(landmark);
    model.postStream.posts[1].cooked = "<p>Refreshed middle</p>";
    this.owner
      .lookup("service:app-events")
      .trigger("topic:current-post-scrolled", {
        postIndex: 2,
        percent: 0.5,
      });
    await waitUntil(() =>
      find(".conversation-map__preview").textContent.includes(
        "Refreshed middle"
      )
    );
    assert.strictEqual(
      find(".conversation-map__landmark"),
      landmark,
      "the same post retains its button when snapshots refresh"
    );
    assert.dom(landmark).isFocused("keyboard focus remains on the landmark");
  });

  test("pointer exit does not remove a keyboard-focused preview", async function (assert) {
    const model = makeTopic();
    await render(
      <template>
        <div class="timeline-container">
          <div class="timeline-scrollarea"><div class="timeline-scroller">Native
              timeline</div></div>
          <ConversationMap @topic={{model}} />
        </div>
      </template>
    );
    await waitFor(".conversation-map__track");
    const clock = sinon.useFakeTimers({
      toFake: ["setTimeout", "clearTimeout"],
    });
    try {
      await triggerEvent(".timeline-scrollarea", "pointerenter", {
        pointerType: "mouse",
      });
      clock.tick(200);
      await settled();
      await focus(".conversation-map__close");
      await triggerEvent(".timeline-scrollarea", "pointerleave", {
        pointerType: "mouse",
      });
      clock.tick(400);
      await settled();
      assert
        .dom(".conversation-map__preview")
        .exists("keyboard focus keeps the hover preview open");
      assert
        .dom(".conversation-map__close")
        .isFocused("the focused control survives pointer exit");
    } finally {
      clock.restore();
    }
  });

  test("filtered topics deactivate the map and restore native navigation", async function (assert) {
    const model = makeTopic();
    await render(
      <template>
        <div class="timeline-container">
          <div class="timeline-scrollarea"><div class="timeline-scroller">Native
              timeline</div></div>
          <ConversationMap @topic={{model}} />
        </div>
      </template>
    );
    await waitFor(".conversation-map__track");
    await triggerKeyEvent(".conversation-map__track", "keydown", "Enter");
    model.postStream.streamFilters = { username_filters: "sam" };
    await settled();
    assert
      .dom(".conversation-map")
      .doesNotExist("a semantic filter change removes the map");
    assert
      .dom(".timeline-scrollarea")
      .doesNotHaveClass("has-conversation-map", "native styling is restored");
    model.postStream.streamFilters = {};
    await waitFor(".conversation-map:not(.is-expanded)");
    assert.dom(".conversation-map").exists("the map can be enabled again");
    assert
      .dom(".conversation-map__preview")
      .doesNotExist("the old preview does not reopen");
  });

  test("filtered topics hide Return without losing the reading anchor", async function (assert) {
    const model = makeTopic();
    model.id = 7123;
    model.bookmarks = [
      { bookmarkable_id: 105, bookmarkable_type: "Post", post_number: 4 },
    ];
    const jump = sinon.stub(DiscourseURL, "jumpToPost");
    const url = sinon.stub(DiscourseURL, "replaceState");
    try {
      await render(
        <template>
          <div class="timeline-container">
            <div class="timeline-scrollarea"><div
                class="timeline-scroller"
              >Native timeline</div></div>
            <ConversationMap @topic={{model}} />
          </div>
        </template>
      );
      await waitFor(".conversation-map__landmark");
      assert.dom(".conversation-map-return").doesNotExist("no anchor yet");
      await click(".conversation-map__landmark");
      await waitUntil(() => jump.calledOnce);
      await waitFor(".conversation-map-return");
      const returnLabel = find(".conversation-map-return").textContent;
      assert.true(jump.calledWith(4), "the landmark navigated first");

      model.postStream.streamFilters = { username_filters: "sam" };
      await settled();
      assert.dom(".conversation-map").doesNotExist("filtered map is absent");
      assert
        .dom(".conversation-map-return")
        .doesNotExist("unavailable Return is not offered");
      assert.true(jump.calledOnce, "filtering does not trigger a return");

      model.postStream.streamFilters = {};
      await waitFor(".conversation-map-return");
      assert.dom(".conversation-map").exists("unfiltered map is restored");
      assert
        .dom(".conversation-map-return")
        .hasText(returnLabel, "the original reading anchor survives");
      await click(".conversation-map-return");
      await waitUntil(() => jump.calledTwice);
      await waitUntil(() => !find(".conversation-map-return"));
      assert.strictEqual(
        jump.secondCall.args[0],
        1,
        "return uses the saved post"
      );
      assert.dom(".conversation-map-return").doesNotExist("success clears it");
    } finally {
      jump.restore();
      url.restore();
    }
  });

  test("non-consecutive post numbers retain ordinal keyboard positions", async function (assert) {
    const model = makeTopic();
    await render(
      <template>
        <div class="timeline-container">
          <div class="timeline-scrollarea"><div class="timeline-scroller">Native
              timeline</div></div>
          <ConversationMap @topic={{model}} />
        </div>
      </template>
    );
    await waitFor(".conversation-map__track");
    await triggerKeyEvent(".conversation-map__track", "keydown", "Enter");
    await triggerKeyEvent(".conversation-map__track", "keydown", "End");
    assert
      .dom(".conversation-map__track")
      .hasAttribute(
        "aria-valuenow",
        "3",
        "the slider uses stream order, not the post number"
      );
    assert
      .dom(".conversation-map__byline")
      .includesText("#9", "the preview still identifies the real post number");
  });
  test("a topic change cancels old measurements without disabling new scroll updates", async function (assert) {
    const model = tracked(makeTopic());
    await render(
      <template>
        <div class="timeline-container"><div
            class="timeline-scrollarea"
          ></div><ConversationMap @topic={{model.value}} /></div>
      </template>
    );
    await waitFor(".conversation-map__track");
    const events = this.owner.lookup("service:app-events");
    const clock = sinon.useFakeTimers({
      toFake: ["requestAnimationFrame", "cancelAnimationFrame"],
    });
    try {
      events.trigger("topic:current-post-scrolled", {
        postIndex: 3,
        percent: 1,
      });
      model.value = { ...makeTopic(), id: 124 };
      await settled();
      clock.tick(20);
      await settled();
      events.trigger("topic:current-post-scrolled", {
        postIndex: 2,
        percent: 0.5,
      });
      clock.tick(20);
      await settled();
      assert
        .dom(".conversation-map__track")
        .hasAttribute(
          "aria-valuenow",
          "2",
          "the new topic keeps receiving reading-position updates"
        );
    } finally {
      clock.restore();
    }
  });
  test("scrolling beyond the cache retains the selected preview but not hidden content", async function (assert) {
    const model = makeTopic();
    await render(
      <template>
        <div class="timeline-container"><div
            class="timeline-scrollarea"
          ></div><ConversationMap @topic={{model}} /></div>
      </template>
    );
    await waitFor(".conversation-map__track");
    await triggerKeyEvent(".conversation-map__track", "keydown", "Enter");
    await triggerKeyEvent(".conversation-map__track", "keydown", "Home");
    assert.dom(".conversation-map__preview").includesText("Opening");

    const opening = model.postStream.posts[0];
    const later = Array.from({ length: 170 }, (_, index) => ({
      id: 1000 + index,
      post_number: 10 + index,
      cooked: `<p>Later post ${index}</p>`,
      username: "sam",
    }));
    model.postStream.posts.push(...later);
    model.postStream.stream.push(...later.map((post) => post.id));
    const events = this.owner.lookup("service:app-events");
    events.trigger("topic:current-post-scrolled", {
      postIndex: 2,
      percent: 0.1,
    });
    await waitUntil(() =>
      find(".conversation-map__footer").textContent.includes("#4")
    );
    assert.dom(".conversation-map__track").hasAttribute("aria-valuenow", "1");
    assert
      .dom(".conversation-map__preview")
      .includesText(
        "Opening",
        "ordinary scrolling keeps the selected metadata"
      );

    opening.cooked = "<p>Edited opening</p>";
    events.trigger("topic:current-post-scrolled", {
      postIndex: 3,
      percent: 0.2,
    });
    await waitUntil(() =>
      find(".conversation-map__footer").textContent.includes("#9")
    );
    assert
      .dom(".conversation-map__preview")
      .includesText("Edited opening", "retained metadata still updates");

    opening.hidden = true;
    events.trigger("topic:current-post-scrolled", {
      postIndex: 4,
      percent: 0.3,
    });
    await waitUntil(() =>
      find(".conversation-map__footer").textContent.includes("#10")
    );
    assert
      .dom(".conversation-map__preview")
      .doesNotIncludeText(
        "Edited opening",
        "selection does not retain hidden content"
      );
    await triggerKeyEvent(".conversation-map__track", "keydown", "Escape");
    assert.dom(".conversation-map__preview").doesNotExist();
    assert.dom(".conversation-map__track").isFocused();
  });

  test("unchanged loaded posts do not churn when the stream exceeds the preview cache", async function (assert) {
    const model = makeTopic();
    model.postStream.posts = Array.from({ length: 161 }, (_, index) => ({
      id: 1000 + index,
      post_number: index + 1,
      cooked: `<p>Post ${index}</p>`,
      username: "sam",
    }));
    model.postStream.stream = model.postStream.posts.map((post) => post.id);
    await render(
      <template>
        <div class="timeline-container"><div
            class="timeline-scrollarea"
          ></div><ConversationMap @topic={{model}} /></div>
      </template>
    );
    await waitFor(".conversation-map__track");
    const createElement = sinon.spy(document, "createElement");
    const events = this.owner.lookup("service:app-events");
    try {
      events.trigger("topic:current-post-scrolled", {
        postIndex: 2,
        percent: 0.1,
      });
      await waitUntil(
        () =>
          find(".conversation-map__track").getAttribute("aria-valuenow") === "2"
      );
      assert.strictEqual(
        createElement.withArgs("template").callCount,
        0,
        "unchanged posts are not reparsed because of cache eviction"
      );
      model.postStream.posts[0].cooked = "<p>Edited opening</p>";
      events.trigger("topic:current-post-scrolled", {
        postIndex: 3,
        percent: 0.2,
      });
      await waitUntil(
        () =>
          find(".conversation-map__track").getAttribute("aria-valuenow") === "3"
      );
      assert.strictEqual(
        createElement.withArgs("template").callCount,
        1,
        "an actual post edit is still inspected"
      );
    } finally {
      createElement.restore();
    }
  });
});
