// Fills the "Observed at container start" section from /runtime.json, which the
// init container writes once per pod (Downward API spec.nodeName + `uname -m`).
// Values are inserted with textContent only.
(function () {
  "use strict";

  var expectedArch = document.documentElement.getAttribute("data-arch");
  var kernelToKubernetesArch = { x86_64: "amd64", aarch64: "arm64" };

  function setText(id, value) {
    var element = document.getElementById(id);
    if (element) {
      element.textContent = value;
    }
  }

  function setCheck(state, message) {
    var element = document.getElementById("arch-check");
    if (element) {
      element.dataset.state = state;
      element.textContent = message;
    }
  }

  fetch("/runtime.json", { cache: "no-store" })
    .then(function (response) {
      if (!response.ok) {
        throw new Error("HTTP " + response.status);
      }
      return response.json();
    })
    .then(function (runtime) {
      setText("node-name", runtime.nodeName || "Not reported");
      setText("pod-name", runtime.podName || "Not reported");
      setText("kernel-arch", runtime.kernelArch || "Not reported");
      setText("recorded-at", runtime.recordedAt || "Not reported");

      if (kernelToKubernetesArch[runtime.kernelArch] === expectedArch) {
        setCheck("ok", "The kernel reports " + runtime.kernelArch + ", which matches the configured " + expectedArch + " architecture.");
      } else {
        setCheck("mismatch", "The kernel reports " + runtime.kernelArch + ", which does not match the configured " + expectedArch + " architecture.");
      }
    })
    .catch(function (error) {
      setCheck("error", "Runtime data is unavailable: /runtime.json could not be read (" + error.message + ").");
    });
})();
