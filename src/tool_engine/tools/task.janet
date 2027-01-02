(def options (haha/subagent/options))
(def allow-background (get options :allow-background))
(def allow-model (get options :allow-model))
(def allow-model-tier (get options :allow-model-tier))
(def default-tier (get options :default-tier))

(def description
  (string "Spawn a sub-agent to work on a self-contained task in parallel with the main conversation.\n"
          "\n"
          "Sub-agents have their own conversation history and return a concise result. Use `subagent_type` \"research\" (default) for read-only investigation or \"general\" for implementation work.\n"
          (if allow-background
            "Set `background` to true to return immediately with a task id; use task_message to steer it and task_stop to cancel it.\n"
            "")
          "Use `resume` with a saved task id to continue a failed or interrupted sub-agent.\n"
          "\n"
          "Examples:\n"
          "  research: {\"description\":\"find auth middleware\",\"prompt\":\"Locate and summarize...\"}\n"
          "  general: {\"description\":\"fix typo\",\"prompt\":\"Update...\",\"subagent_type\":\"general\"}"))

(def properties @{:description @{:type "string" :description "Short human-readable description of the task"}})
(put properties :prompt @{:type "string" :description "Complete instructions for the sub-agent"})
(put properties :subagent_type @{:type "string" :enum ["research" "general"] :description "Sub-agent type (default: research)"})
(put properties :resume @{:type "string" :description "Saved task id to resume"})
(put properties :output_schema @{:type "object" :description "JSON Schema the sub-agent must satisfy by calling structured_output"})
(when allow-model-tier
  (put properties :model_tier @{:type "string" :enum ["strong" "medium" "weak"] :description "Model tier for the sub-agent"}))
(when allow-model
  (put properties :model @{:type "string" :description "Exact model spec <provider>/<model>"}))
(when allow-background
  (put properties :background @{:type "boolean" :description "Run in the background and return a task receipt"}))

(def schema
  {:type "object"
   :properties properties})

(defn non-empty-string? [v]
  (and (string? v) (> (length (string/trim v)) 0)))

(defn result [text output annotation is-error]
  {:text text :output output :annotation annotation :is-error is-error})

(defn error-result [text]
  (result text text "" true))

(defn header [input]
  (when (or (table? input) (struct? input))
    (def desc (get input :description))
    (def resume (get input :resume))
    (cond
      (non-empty-string? desc) (string/trim desc)
      (non-empty-string? resume) resume
      nil)))

(defn validate [input]
  (let [resume (get input :resume)
        resuming (not (nil? resume))
        description (get input :description)
        prompt (get input :prompt)
        kind (get input :subagent_type)
        output-schema (get input :output_schema)
        model (get input :model)
        model-tier (get input :model_tier)
        background (get input :background)]
    (cond
      (and resuming (not (non-empty-string? resume)))
      "invalid arguments for task: 'resume' must be a non-empty task id"

      (and resuming (or (not (nil? kind)) (not (nil? output-schema)) (not (nil? model)) (not (nil? model-tier))))
      "invalid arguments for task: with 'resume', only resume, prompt, description and background are allowed"

      (and (not resuming) (not (non-empty-string? description)))
      "invalid arguments for task: 'description' is required for a new task"

      (and (not resuming) (not (non-empty-string? prompt)))
      "invalid arguments for task: 'prompt' is required for a new task"

      (and (not resuming) (not (nil? kind)) (not (and (string? kind) (or (= kind "research") (= kind "general")))))
      "invalid arguments for task: subagent_type must be 'research' or 'general'"

      (and (not (nil? output-schema)) (not (or (table? output-schema) (struct? output-schema))))
      "invalid arguments for task: output_schema must be a JSON Schema object"

      (and (not (nil? output-schema)) (not (= (get output-schema :type) "object")))
      "invalid arguments for task: output_schema root must have type \"object\""

      (and (not (nil? model)) (not allow-model))
      "invalid arguments for task: exact model selection is disabled by the subagents configuration"

      (and (not (nil? model)) (not (non-empty-string? model)))
      "invalid arguments for task: 'model' must be a non-empty <provider>/<model> string"

      (and (not (nil? model-tier)) (not allow-model-tier))
      "invalid arguments for task: model_tier selection is disabled by the subagents configuration"

      (and (not (nil? model-tier)) (not (and (string? model-tier) (or (= model-tier "strong") (= model-tier "medium") (= model-tier "weak")))))
      "invalid arguments for task: model_tier must be 'strong', 'medium', or 'weak'"

      (not (or (nil? background) (boolean? background)))
      "invalid arguments for task: 'background' must be a boolean"

      (and (= background true) (not allow-background))
      "invalid arguments for task: background tasks are disabled by the subagents configuration"

      nil)))

(defn handler [input]
  (if (not (or (table? input) (struct? input)))
    (error-result "invalid arguments for task: expected a JSON object")
    (let [err (validate input)]
      (if (not (nil? err))
        (error-result err)
        (let [resume (get input :resume)
              kind (get input :subagent_type)
              output-schema (get input :output_schema)
              model (get input :model)
              model-tier (get input :model_tier)
              background (get input :background)
              req @{:description (or (get input :description) "")
                   :prompt (or (get input :prompt) "")
                   :background (= background true)}]
          (when (nil? resume) (put req :subagent_type (or kind "research")))
          (when (not (nil? resume)) (put req :resume resume))
          (when (not (nil? output-schema)) (put req :output_schema output-schema))
          (when (not (nil? model)) (put req :model model))
          (when (not (nil? model-tier)) (put req :model_tier model-tier))
          (let [res (try (haha/subagent/run req) ([err] {:error (string err)}))]
            (if (and (or (table? res) (struct? res)) (get res :error))
              (error-result (string "task: " (get res :error)))
              (let [text (or (get res :text) "")
                    output (or (get res :output) text)
                    annotation (or (get res :annotation) "")
                    is-error (get res :is-error)
                    resumable (get res :resumable)
                    task-id (get res :task-id)
                    final-text (if (and (= is-error true) (= resumable true) (string? task-id) (> (length task-id) 0))
                                 (string text "\n\nResume this task with the task tool using resume: \"" task-id "\"")
                                 text)]
                (result final-text output annotation (= is-error true))))))))))

(haha/register-tool
  {:name "task"
   :description description
   :schema schema
   :audiences "main"
   :handler handler
   :header header})
