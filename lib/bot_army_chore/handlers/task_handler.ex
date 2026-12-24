defmodule BotArmyChore.Handlers.TaskHandler do
  @moduledoc """
  Handles chore task-related events for the Chore bot.

  This module processes incoming chore task messages:
  - `chore.task.create` - Create a new chore task
  - `chore.task.assign` - Assign chore to household member
  - `chore.task.complete` - Mark chore as complete
  - `chore.task.uncomplete` - Take back the last completion, and the schedule it displaced
  - `chore.task.archive` - Put a chore away ("I stopped doing this one")
  - `chore.task.restore` - Take a chore back out of the drawer

  Each operation validates the input and publishes response events.
  """

  require Logger

  # What each door cannot answer without. A door that leaves a field out gets the fleet's
  # `missing_fields` refusal naming the field, not silence: measured 2026-12-24,
  # `chore.task.complete` with no `task_id` answered **nothing at all** for five seconds, because
  # the refusal code `{:missing_field, "task_id"}` reached `Reply.error/2`, which calls
  # `Atom.to_string/1` on it and raised before anything was published. A caller cannot tell a
  # dropped frame from a landed press, so the tuple is unwrapped here and the door answers.
  @requires %{
    "chore.task.create" => ["title", "frequency", "category"],
    "chore.task.complete" => ["task_id"],
    "chore.task.assign" => ["task_id", "assigned_to"],
    "chore.task.archive" => ["task_id"],
    "chore.task.restore" => ["task_id"],
    "chore.task.uncomplete" => ["task_id"]
  }

  @doc "The fields a chore door cannot answer without."
  def required_fields(subject), do: Map.get(@requires, subject, [])

  @doc """
  Handle chore task creation event.

  Validates the task data and publishes a task.created event.
  """
  def handle_create(message, reply_to \\ nil) do
    event_id = message["event_id"]
    payload = payload_of(message)
    %{tenant_id: tenant_id, user_id: user_id} = BotArmyLibraryCore.Tenant.extract_context(message)

    # Stamp context into payload
    stamped_payload =
      payload
      |> Map.merge(%{
        "tenant_id" => tenant_id,
        "user_id" => user_id
      })
      |> stamp_due_day()

    case validate_create_payload(stamped_payload) do
      :ok ->
        case task_store().create(stamped_payload) do
          {:ok, task} ->
            Logger.info("Chore task created: event_id=#{event_id}, task_id=#{task["id"]}")
            answer(reply_to, {:ok, %{"chore" => task}})

            BotArmyLibraryRuntime.Outcomes.emit("chore", "task", "chore_created", 1,
              metadata: %{task_id: task["id"], tenant_id: tenant_id}
            )

            publish_event(
              "chore.task.created",
              Map.put(stamped_payload, "task_id", task["id"]),
              event_id,
              tenant_id,
              user_id
            )

          {:error, reason} ->
            Logger.warning("Failed to persist chore task: #{inspect(reason)}")

            BotArmyLibraryRuntime.Outcomes.emit("chore", "task", "chore_create_failed", 0,
              metadata: %{reason: inspect(reason), tenant_id: tenant_id}
            )

            publish_error(event_id, reason, "Failed to persist chore task", tenant_id, user_id)
        end

      {:error, reason} ->
        refuse(
          reply_to,
          "chore.task.create",
          "a chore needs a title, a category and a cadence",
          reason
        )

        Logger.warning("Invalid chore task payload: #{inspect(reason)}")

        BotArmyLibraryRuntime.Outcomes.emit("chore", "task", "chore_create_invalid", 0,
          metadata: %{reason: inspect(reason), tenant_id: tenant_id}
        )

        publish_error(event_id, reason, "Invalid chore task data", tenant_id, user_id)
    end
  end

  @doc """
  Handle chore assignment event.

  Validates the assignment data and publishes a task.assigned event.
  """
  def handle_assign(message) do
    event_id = message["event_id"]
    payload = message["payload"]
    %{tenant_id: tenant_id, user_id: user_id} = BotArmyLibraryCore.Tenant.extract_context(message)

    case validate_assign_payload(payload) do
      :ok ->
        case task_store().update(payload["task_id"], %{"assigned_to" => payload["assigned_to"]}) do
          {:ok, _task} ->
            Logger.info(
              "Chore task assigned: event_id=#{event_id}, task_id=#{payload["task_id"]}"
            )

            BotArmyLibraryRuntime.Outcomes.emit("chore", "task", "chore_assigned", 1,
              metadata: %{
                task_id: payload["task_id"],
                assigned_to: payload["assigned_to"],
                tenant_id: tenant_id
              }
            )

            publish_event("chore.task.assigned", payload, event_id, tenant_id, user_id)

          {:error, :not_found} ->
            Logger.warning("Task not found: #{payload["task_id"]}")

            BotArmyLibraryRuntime.Outcomes.emit("chore", "task", "chore_assign_not_found", 0,
              metadata: %{task_id: payload["task_id"], tenant_id: tenant_id}
            )

            publish_error(event_id, :not_found, "Task not found", tenant_id, user_id)

          {:error, reason} ->
            Logger.warning("Failed to assign task: #{inspect(reason)}")

            BotArmyLibraryRuntime.Outcomes.emit("chore", "task", "chore_assign_failed", 0,
              metadata: %{
                task_id: payload["task_id"],
                reason: inspect(reason),
                tenant_id: tenant_id
              }
            )

            publish_error(event_id, reason, "Failed to assign task", tenant_id, user_id)
        end

      {:error, reason} ->
        Logger.warning("Invalid chore assignment payload: #{inspect(reason)}")
        publish_error(event_id, reason, "Invalid assignment data", tenant_id, user_id)
    end
  end

  @doc """
  Handle chore assignment rotation event.

  Rotates the assignment to the next household member and updates the task.
  """
  def handle_rotate(message) do
    event_id = message["event_id"]
    payload = message["payload"]
    %{tenant_id: tenant_id, user_id: user_id} = BotArmyLibraryCore.Tenant.extract_context(message)

    case validate_rotate_payload(payload) do
      :ok ->
        task_id = payload["task_id"]

        case rotate_assignment(tenant_id, task_id) do
          {:ok, next_person} ->
            Logger.info(
              "Chore rotated: event_id=#{event_id}, task_id=#{task_id}, assigned_to=#{next_person}"
            )

            BotArmyLibraryRuntime.Outcomes.emit("chore", "task", "chore_rotated", 1,
              metadata: %{task_id: task_id, assigned_to: next_person, tenant_id: tenant_id}
            )

            publish_event(
              "chore.task.assigned",
              %{"task_id" => task_id, "assigned_to" => next_person},
              event_id,
              tenant_id,
              user_id
            )

          {:error, reason} ->
            Logger.warning("Failed to rotate assignment: #{inspect(reason)}")
            publish_error(event_id, reason, "Failed to rotate assignment", tenant_id, user_id)
        end

      {:error, reason} ->
        Logger.warning("Invalid rotation payload: #{inspect(reason)}")
        publish_error(event_id, reason, "Invalid rotation data", tenant_id, user_id)
    end
  end

  @doc """
  Handle chore completion event.

  Validates the completion data and publishes a task.completed event.
  """
  def handle_complete(message, reply_to \\ nil) do
    event_id = message["event_id"]
    payload = payload_of(message)
    %{tenant_id: tenant_id, user_id: user_id} = BotArmyLibraryCore.Tenant.extract_context(message)

    case validate_complete_payload(payload) do
      :ok ->
        case task_store().complete(payload["task_id"]) do
          {:ok, task} ->
            Logger.info(
              "Chore task completed: event_id=#{event_id}, task_id=#{payload["task_id"]}"
            )

            BotArmyLibraryRuntime.Outcomes.emit("chore", "task", "chore_completed", 1,
              metadata: %{task_id: payload["task_id"], tenant_id: tenant_id}
            )

            # Record outcome: assigned chore was completed
            try do
              BotArmyLibraryLearning.OutcomeTracker.record(
                payload["task_id"],
                "chore.completion",
                "assigned",
                "completed",
                :chore_outcome_tracker
              )
            rescue
              _ -> :ok
            end

            advance_recurring_task(tenant_id, task)
            answer(reply_to, {:ok, %{"chore" => task}})
            publish_event("chore.task.completed", payload, event_id, tenant_id, user_id)

          {:error, :already_completed} ->
            # Not an error the device should retry: the first press landed. Saying so is the
            # point — a card that answered "done" again would let a slow answer plus a retry
            # look like two chores and two occasions.
            answer(
              reply_to,
              {:error, "that one was already counted a moment ago", :already_completed}
            )

            Logger.info("Repeat completion ignored: task_id=#{payload["task_id"]}")

          {:error, :not_found} ->
            answer(reply_to, {:error, "that chore is not on the list", :not_found})
            Logger.warning("Task not found: #{payload["task_id"]}")
            publish_error(event_id, :not_found, "Task not found", tenant_id, user_id)

          {:error, reason} ->
            answer(reply_to, {:error, "the house could not finish that chore", :write_failed})
            Logger.warning("Failed to complete task: #{inspect(reason)}")
            publish_error(event_id, reason, "Failed to complete task", tenant_id, user_id)
        end

      {:error, reason} ->
        refuse(reply_to, "chore.task.complete", "that press did not name a chore", reason)
        Logger.warning("Invalid chore completion payload: #{inspect(reason)}")
        publish_error(event_id, reason, "Invalid completion data", tenant_id, user_id)
    end
  end

  @doc """
  Put a chore away — "I stopped doing this one".

  The row is marked, not deleted, so the same chore can come back with its own id and its
  own history. The reply carries the marked row, which is how a caller can draw an undo
  line without having to remember what it sent.
  """
  def handle_archive(message, reply_to \\ nil) do
    with_task_id(message, reply_to, "chore.task.archived", fn task_id,
                                                              tenant_id,
                                                              user_id,
                                                              event_id ->
      case task_store().archive(task_id) do
        {:ok, task} ->
          answer(reply_to, {:ok, %{"chore" => task}})

          publish_event(
            "chore.task.archived",
            %{"task_id" => task_id},
            event_id,
            tenant_id,
            user_id
          )

        {:error, :not_found} ->
          answer(reply_to, {:error, "that chore is not on the list", :not_found})

        {:error, reason} ->
          Logger.warning("Failed to archive chore: #{inspect(reason)}")
          answer(reply_to, {:error, "the house could not put that chore away", :write_failed})
      end
    end)
  end

  @doc "Take a chore back out of the drawer. Clears the mark; changes nothing else."
  def handle_restore(message, reply_to \\ nil) do
    with_task_id(message, reply_to, "chore.task.restored", fn task_id,
                                                              tenant_id,
                                                              user_id,
                                                              event_id ->
      case task_store().restore(task_id) do
        {:ok, task} ->
          answer(reply_to, {:ok, %{"chore" => task}})

          publish_event(
            "chore.task.restored",
            %{"task_id" => task_id},
            event_id,
            tenant_id,
            user_id
          )

        {:error, :not_found} ->
          answer(reply_to, {:error, "that chore is not on the list", :not_found})

        {:error, reason} ->
          Logger.warning("Failed to restore chore: #{inspect(reason)}")
          answer(reply_to, {:error, "the house could not bring that chore back", :write_failed})
      end
    end)
  end

  @doc """
  Undo a completion.

  Answers `{:error, :no_completion}` when there is nothing recorded to take back, because a
  press that reports success without changing anything teaches the caller to distrust it.
  """
  def handle_uncomplete(message, reply_to \\ nil) do
    with_task_id(message, reply_to, "chore.task.uncompleted", fn task_id,
                                                                 tenant_id,
                                                                 user_id,
                                                                 event_id ->
      case task_store().uncomplete(task_id) do
        {:ok, task} ->
          answer(reply_to, {:ok, %{"chore" => task}})

          publish_event(
            "chore.task.uncompleted",
            %{"task_id" => task_id},
            event_id,
            tenant_id,
            user_id
          )

        {:error, :no_completion} ->
          answer(reply_to, {:error, "there is no completion to take back", :no_completion})

        {:error, :not_found} ->
          answer(reply_to, {:error, "that chore is not on the list", :not_found})

        {:error, reason} ->
          Logger.warning("Failed to undo chore completion: #{inspect(reason)}")
          answer(reply_to, {:error, "the house could not take that back", :write_failed})
      end
    end)
  end

  # One press, one id, one shape of refusal. The three lifecycle writes differ only in which
  # store call they make and what they say when it works, so the plumbing lives here once.
  defp with_task_id(message, reply_to, event, fun) do
    event_id = message["event_id"]
    payload = payload_of(message)
    %{tenant_id: tenant_id, user_id: user_id} = BotArmyLibraryCore.Tenant.extract_context(message)

    case require_field(payload, "task_id") do
      :ok ->
        fun.(payload["task_id"], tenant_id, user_id, event_id)

      {:error, reason} ->
        Logger.warning("Invalid chore lifecycle payload: #{inspect(reason)}")
        refuse(reply_to, event, "that press did not name a chore", reason)
    end
  end

  # Private functions

  # A request/reply verb is asked two ways: the fleet wraps arguments in `"payload"`, a surface
  # sends them flat. One rule, read here so no handler has to know which caller it has.
  defp payload_of(message) when is_map(message), do: message["payload"] || message
  defp payload_of(_message), do: %{}

  # A refusal, built where a test can read it. Two shapes: a field the door needed and did not
  # get answers in the fleet's `missing_fields` shape (`missing` is what a caller retries on); a
  # refusal that needs nothing in particular answers its sentence, and its code is an atom —
  # never a tuple, because a tuple cannot be encoded and a door that raises publishes nothing.
  defp refuse(nil, _subject, _sentence, _reason), do: :ok

  defp refuse(reply_to, subject, sentence, reason) do
    BotArmyChore.NATS.Consumer.publish_raw(reply_to, refusal_body(subject, sentence, reason))
  end

  @doc "The body a chore door refuses with. Pure, so the sentence and the code are testable."
  def refusal_body(subject, _sentence, {:missing_field, field}) do
    BotArmyLibraryRuntime.NATS.Reply.missing_fields(subject, required_fields(subject), [field])
  end

  def refusal_body(_subject, sentence, reason) do
    BotArmyLibraryRuntime.NATS.Reply.error(sentence, code_of(reason))
  end

  defp code_of(reason) when is_atom(reason), do: reason

  defp code_of(reason) do
    Logger.error("Refusal code is not an atom: #{inspect(reason)}")
    :refusal_not_encoded
  end

  # The answer to a press, when the caller left a reply address. A fire-and-forget publish gets
  # the same work done and no answer, which is what the discord check-in does today.
  defp answer(nil, _answer), do: :ok

  defp answer(reply_to, {:ok, data}) do
    BotArmyChore.NATS.Consumer.publish_raw(reply_to, BotArmyLibraryRuntime.NATS.Reply.ok(data))
  end

  defp answer(reply_to, {:error, sentence, code}) when is_atom(code) do
    BotArmyChore.NATS.Consumer.publish_raw(
      reply_to,
      BotArmyLibraryRuntime.NATS.Reply.error(sentence, code)
    )
  end

  # A chore written down without a day is on the list **today**.
  #
  # `frequency` says how often a chore comes back; it is not a deferral, and reading it as
  # one hid every chore the panel creates from the bot's own reminder loop. A row with no
  # `due_date` never satisfies `open_and_dated?/1` in `BotArmyChore.Scheduler`, so the chore
  # sat on the card while the loop that is supposed to speak about it had nothing to speak
  # about — "every week" added on Sunday is due today and again next week, not due next
  # Sunday. A day the caller did send is kept exactly as sent, including one in the past:
  # the bot does not know better than the person who wrote it down.
  defp stamp_due_day(payload) when is_map(payload) do
    case Map.get(payload, "due_date") do
      date when is_binary(date) ->
        if String.trim(date) == "", do: Map.put(payload, "due_date", today()), else: payload

      _ ->
        Map.put(payload, "due_date", today())
    end
  end

  defp today, do: Date.utc_today() |> Date.to_iso8601()

  defp validate_create_payload(payload) when is_map(payload) do
    with :ok <- require_field(payload, "title"),
         :ok <- require_field(payload, "frequency"),
         :ok <- require_field(payload, "category") do
      :ok
    else
      error -> error
    end
  end

  defp validate_create_payload(_), do: {:error, :invalid_payload}

  defp validate_assign_payload(payload) when is_map(payload) do
    with :ok <- require_field(payload, "task_id"),
         :ok <- require_field(payload, "assigned_to") do
      :ok
    else
      error -> error
    end
  end

  defp validate_assign_payload(_), do: {:error, :invalid_payload}

  defp validate_rotate_payload(payload) when is_map(payload) do
    require_field(payload, "task_id")
  end

  defp validate_rotate_payload(_), do: {:error, :invalid_payload}

  defp rotate_assignment(tenant_id, task_id) do
    members = Application.get_env(:bot_army_chore, :household_members, [])

    case BotArmyChore.TaskStore.get(tenant_id, task_id) do
      {:ok, task} ->
        current_person = task["assigned_to"]
        next_person = get_next_member(current_person, members)

        case BotArmyChore.TaskStore.update(task_id, %{"assigned_to" => next_person}) do
          {:ok, _} -> {:ok, next_person}
          {:error, reason} -> {:error, reason}
        end

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp get_next_member(current, members) when is_list(members) and members != [] do
    case Enum.find_index(members, &(&1 == current)) do
      nil -> List.first(members)
      idx -> Enum.at(members, rem(idx + 1, length(members)))
    end
  end

  defp get_next_member(_, _), do: nil

  defp validate_complete_payload(payload) when is_map(payload) do
    require_field(payload, "task_id")
  end

  defp validate_complete_payload(_), do: {:error, :invalid_payload}

  defp require_field(payload, field) do
    case payload do
      %{^field => value} when value not in [nil, ""] -> :ok
      _ -> {:error, {:missing_field, field}}
    end
  end

  defp publish_event(event_type, payload, event_id, tenant_id, user_id) do
    event_data = %{
      "event" => event_type,
      "event_id" => UUID.uuid4(),
      "timestamp" => DateTime.utc_now() |> DateTime.to_iso8601(),
      "source" => "bot_army_chore",
      "source_node" => get_node_name(),
      "triggered_by" => "chore.bot",
      "schema_version" => "1.0",
      "tenant_id" => tenant_id,
      "user_id" => user_id,
      "payload" => %{
        "task_id" => Map.get(payload, "task_id"),
        "title" => Map.get(payload, "title"),
        "frequency" => Map.get(payload, "frequency"),
        "assigned_to" => Map.get(payload, "assigned_to"),
        "triggered_by_event_id" => event_id
      }
    }

    case BotArmyChore.NATS.Publisher.publish(event_data) do
      :ok -> Logger.debug("Published event: #{event_type}")
      {:error, reason} -> Logger.error("Failed to publish event: #{inspect(reason)}")
    end
  end

  defp publish_error(event_id, reason, message, tenant_id, user_id) do
    error_event = %{
      "event" => "chore.error",
      "event_id" => UUID.uuid4(),
      "timestamp" => DateTime.utc_now() |> DateTime.to_iso8601(),
      "source" => "bot_army_chore",
      "source_node" => get_node_name(),
      "triggered_by" => "chore.bot",
      "schema_version" => "1.0",
      "tenant_id" => tenant_id,
      "user_id" => user_id,
      "payload" => %{
        "error" => message,
        "reason" => inspect(reason),
        "triggered_by_event_id" => event_id
      }
    }

    case BotArmyChore.NATS.Publisher.publish(error_event) do
      :ok -> Logger.debug("Published error event")
      {:error, err} -> Logger.error("Failed to publish error: #{inspect(err)}")
    end
  end

  defp get_node_name do
    node() |> Atom.to_string()
  end

  defp advance_recurring_task(_tenant_id, %{"frequency" => freq, "id" => id})
       when freq not in [nil, "once"] do
    task_store().set_next_due(id, compute_next_due(freq))
  end

  defp advance_recurring_task(_tenant_id, _), do: :ok

  defp compute_next_due("daily"), do: DateTime.add(DateTime.utc_now(), 1, :day)
  defp compute_next_due("weekly"), do: DateTime.add(DateTime.utc_now(), 7, :day)
  defp compute_next_due("monthly"), do: DateTime.add(DateTime.utc_now(), 30, :day)
  defp compute_next_due("yearly"), do: DateTime.add(DateTime.utc_now(), 365, :day)
  defp compute_next_due(_), do: DateTime.add(DateTime.utc_now(), 7, :day)

  defp task_store, do: Application.get_env(:bot_army_chore, :task_store, BotArmyChore.TaskStore)
end
