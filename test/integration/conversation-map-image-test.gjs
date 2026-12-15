import { tracked } from "@glimmer/tracking";
import { render, settled, triggerEvent, waitUntil } from "@ember/test-helpers";
import { module, test } from "qunit";
import { setupRenderingTest } from "discourse/tests/helpers/component-test";
import ConversationMapImage from "../../discourse/components/conversation-map-image.gjs";

module("Integration | Component | ConversationMapImage", function (hooks) {
  setupRenderingTest(hooks);

  test("native picture selection respects type and media without promoting skipped sources", async function (assert) {
    const root = "/images/discourse-logo-sketch.png";
    const image = {
      url: root + "?fallback",
      alt: "Native picture",
      pictureSources: [
        { srcset: root + "?unsupported 1x", type: "image/not-a-real-type" },
        { srcset: root + "?nonmatching 1x", media: "(max-width: 0px)" },
        {
          srcset: root + "?native 1x",
          type: "image/png",
          media: "(min-width: 1px)",
        },
      ],
    };
    await render(
      <template><ConversationMapImage @image={{image}} /></template>
    );
    await waitUntil(() =>
      document
        .querySelector("#ember-testing img")
        ?.currentSrc.endsWith("?native")
    );
    assert.dom("picture source").exists({ count: 3 });
    assert.dom("picture img").hasAttribute("src", image.url);
    assert.dom("picture img").hasAttribute("alt", image.alt);
  });

  test("picture failure retires native sources once and rejects errors from retired nodes", async function (assert) {
    class Fixture {
      @tracked
      image = {
        url: "/images/discourse-logo-sketch.png?fallback",
        fallbacks: ["/images/discourse-logo-sketch.png?last"],
        alt: "First picture",
        pictureSources: [
          {
            srcset: "/images/discourse-logo-sketch.png?native 1x",
            type: "image/png",
          },
        ],
      };
    }
    const fixture = new Fixture();
    await render(
      <template><ConversationMapImage @image={{fixture.image}} /></template>
    );
    const retired = document.querySelector("#ember-testing picture img");
    await waitUntil(() => retired.currentSrc.endsWith("?native"));
    await triggerEvent(retired, "error", { bubbles: false });
    assert.dom("picture").doesNotExist();
    assert.dom("img").hasAttribute("src", fixture.image.url);
    retired.dispatchEvent(new Event("error"));
    await settled();
    assert
      .dom("img")
      .hasAttribute(
        "src",
        fixture.image.url,
        "retired picture errors cannot advance the fallback"
      );
    await triggerEvent("img", "error", { bubbles: false });
    assert.dom("img").hasAttribute("src", fixture.image.fallbacks[0]);
    await triggerEvent("img", "error", { bubbles: false });
    assert.dom("img").doesNotExist();
    fixture.image = { ...fixture.image, alt: "Another picture" };
    await settled();
    assert.dom("picture img").hasAttribute("alt", "Another picture");
    await waitUntil(() =>
      document
        .querySelector("#ember-testing picture img")
        ?.currentSrc.endsWith("?native")
    );
  });

  test("failed candidates advance once and exhaustion removes the broken image", async function (assert) {
    const image = {
      url: "/images/discourse-logo-sketch.png?preferred",
      fallbacks: [
        "/images/discourse-logo-sketch.png?alternate",
        "/images/discourse-logo-sketch.png?original",
      ],
      alt: "A preserved photo description",
    };
    await render(
      <template><ConversationMapImage @image={{image}} /></template>
    );
    assert.dom("img").hasAttribute("src", image.url);
    assert.dom("img").hasAttribute("alt", image.alt);
    await triggerEvent("img", "error", { bubbles: false });
    assert.dom("img").hasAttribute("src", image.fallbacks[0]);
    await triggerEvent("img", "error", { bubbles: false });
    assert.dom("img").hasAttribute("src", image.fallbacks[1]);
    await triggerEvent("img", "error", { bubbles: false });
    assert.dom("img").doesNotExist("exhaustion never leaves a broken icon");
  });

  test("new image arguments reset failure state even when the preferred URL is reused", async function (assert) {
    class Fixture {
      @tracked
      image = {
        url: "/images/discourse-logo-sketch.png?reused",
        alt: "First post",
      };
    }
    const fixture = new Fixture();
    await render(
      <template><ConversationMapImage @image={{fixture.image}} /></template>
    );
    await triggerEvent("img", "error", { bubbles: false });
    assert.dom("img").doesNotExist();
    fixture.image = {
      url: "/images/discourse-logo-sketch.png?reused",
      alt: "Another post",
    };
    // The same component instance must not inherit the previous failure.
    await settled();
    assert.dom("img").hasAttribute("src", fixture.image.url);
    assert.dom("img").hasAttribute("alt", "Another post");
  });
});
