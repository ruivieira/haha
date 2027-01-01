(def description
  "Run a shell command with /bin/sh -c in the current working directory.")

(defn valid-command [input]
  (when (or (table? input) (struct? input))
    (def cmd (get input :command))
    (when (and (string? cmd) (> (length (string/trim cmd)) 0))
      cmd)))

(defn invalid-arguments-result []
  (def msg
    "invalid arguments for bash: expected a JSON object with a non-empty string field 'command'")
  {:text msg :output msg :annotation "" :is-error true})

(defn handler [input]
  (def cmd (valid-command input))
  (if (nil? cmd)
    (invalid-arguments-result)
    (let [res (try (haha/run cmd {:timeout 120}) ([err] {:spawn-error (string err)}))]
      (if (get res :spawn-error)
        (let [msg (string (get res :spawn-error))]
          {:text msg :output msg :annotation "" :is-error true})
        (let [timed-out (get res :timed-out)
              cancelled (get res :cancelled)
              signal (get res :signal)
              status (get res :status)
              raw (or (get res :output) "")
              annotation (cond
                           cancelled "Cancelled"
                           timed-out "Timed out"
                           (not (nil? signal)) (string "Terminated by signal " signal)
                           (not (nil? status)) (string "Exit code: " status)
                           "Unknown exit status")
              is-error (not (and (not cancelled)
                                 (not timed-out)
                                 (nil? signal)
                                 (not (nil? status))
                                 (= status 0)))
              raw-with-newline (if (and (> (length raw) 0)
                                       (not (string/has-suffix? "\n" raw)))
                                  (string raw "\n")
                                  raw)
              llm-full (string raw-with-newline annotation)
              llm-text (haha/truncate-output llm-full 16384)
              raw-output (haha/truncate-output raw 16384)]
          {:text llm-text
           :output raw-output
           :annotation annotation
           :is-error is-error})))))

(defn header [input]
  (valid-command input))

(defn scope [input]
  (when (or (table? input) (struct? input))
    (get input :command)))

(haha/register-tool
  {:name "bash"
   :description description
   :schema {:type "object"
            :properties {:command {:type "string"
                                   :description "The shell command to execute."}}
            :required ["command"]}
   :timeout 120
   :handler handler
   :header header
   :scope scope})
