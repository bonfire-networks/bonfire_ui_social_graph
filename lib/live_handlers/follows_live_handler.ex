defmodule Bonfire.Social.Graph.Follows.LiveHandler do
  use Bonfire.UI.Common.Web, :live_handler

  # a guest is sent to the remote interaction flow by the handler itself (follow), and pages through the lists
  @guest_allowed_events ~w(follow load_more preload_more)
  import Untangle
  # alias Bonfire.Boundaries.Circles

  def handle_event("follow", %{"id" => id} = params, socket) do
    # debug(socket)

    if String.contains?(id, ",") do
      # batch follow
      if current_user = current_user(socket) do
        results =
          Bonfire.Social.Graph.Follows.batch_follow(current_user, String.split(id, ","))
          |> debug("batch follow result")

        # each person's own button, if it is on the page, shows what happened to them
        for {followed_id, {:ok, followed}} <- results do
          ComponentID.send_updates(Bonfire.UI.Social.Graph.FollowButtonLive, followed_id,
            my_follow: followed_or_requested(followed)
          )
        end

        # TODO: handle errors

        {:noreply, socket |> assign_flash(:info, l("Attempted to follow them all..."))}
      end
    else
      # the event can only carry an id: the socket's object when it is that one, as `Follows.follow/3` answers `:follow` and `:request` in a single query for a struct and has to fetch first for an id
      object = assigned_object_or_id(socket, id)

      with {:ok, current_user} <- current_user_or_remote_interaction(socket, "follow", object),
           {:ok, followed} <- Bonfire.Social.Graph.Follows.follow(current_user, object) do
        # the group's own follow has taken effect, the modal is an optional extra
        maybe_offer_group_topics(socket, current_user, object, :follow)

        ComponentID.send_assigns(
          e(params, "component", Bonfire.UI.Social.Graph.FollowButtonLive),
          id,
          [my_follow: followed_or_requested(followed)],
          socket
        )
      else
        e ->
          # logged as an error, since the flash says nothing of why (eg. `:not_permitted`)
          error(e, "Could not follow")
          {:error, "Could not follow"}
      end
    end
  end

  def handle_event("unfollow", %{"id" => id} = params, socket) do
    user = current_user_required!(socket)
    object = assigned_object_or_id(socket, id)

    with _ <- Bonfire.Social.Graph.Follows.unfollow(user, id) do
      maybe_offer_group_topics(socket, user, object, :unfollow)

      set = [
        my_follow: false
      ]

      ComponentID.send_assigns(
        e(params, "component", Bonfire.UI.Social.Graph.FollowButtonLive),
        id,
        set,
        socket
      )

      # TODO: handle errors
    end
  end

  # Disabled: join requests are reviewed with the `review` event of `Bonfire.Social.Requests.LiveHandler`, which sends each kind of request to what decides it, so nothing sends this any more (delete once that has settled), together with `current_request_status/2` below
  # def handle_event(
  #       "review_join_request",
  #       %{"request_id" => request_id, "decision" => decision},
  #       socket
  #     )
  #     when decision in ["approve", "decline"] do
  #   current_user = current_user_required!(socket)
  #
  #   {decide, status} =
  #     if decision == "approve",
  #       do: {&Bonfire.Social.Graph.Follows.accept/2, :approved},
  #       else: {&Bonfire.Social.Graph.Follows.ignore/2, :declined}
  #
  #   case decide.(request_id, current_user: current_user) do
  #     {:ok, _} ->
  #       socket = assign(socket, request_status: status, request_error: nil)
  #
  #       # a list around the buttons that shows more than the request (eg. counts) asks to be told, through the `on_decided` it passed: `{component_module, component_id}`
  #       with {module, component_id} <- e(assigns(socket), :on_decided, nil) do
  #         Phoenix.LiveView.send_update(module,
  #           id: component_id,
  #           request_decided: %{request_id: request_id, status: status}
  #         )
  #       end
  #
  #       {:noreply,
  #        if(status == :approved,
  #          do: assign_flash(socket, :info, l("Join request approved")),
  #          else: socket
  #        )}
  #
  #     reason ->
  #       error(reason, "Could not review join request")
  #
  #       # a request decided, withdrawn or replaced elsewhere can't be retried, so show where it stands now
  #       case current_request_status(request_id, current_user) do
  #         status when status == socket.assigns.request_status ->
  #           {:noreply,
  #            assign(socket, request_error: l("Could not update this request. Please try again."))}
  #
  #         status ->
  #           {:noreply, assign(socket, request_status: status, request_error: nil)}
  #       end
  #   end
  # end

  def handle_event("accept", %{"id" => request_id} = _params, socket) do
    # debug(socket)

    with {:ok, _follow} <-
           Bonfire.Social.Graph.Follows.accept(request_id,
             current_user: current_user_required!(socket)
           ) do
      {:noreply, socket}
    else
      e ->
        error(e, l("There was an error when trying to accept the request"))
    end
  end

  # how a follow request is declined: it is only marked ignored, nothing is sent to the requester, who can ask again
  def handle_event("ignore", %{"id" => request_id} = _params, socket) do
    with {:ok, _request} <-
           Bonfire.Social.Graph.Follows.ignore(request_id,
             current_user: current_user_required!(socket)
           ) do
      {:noreply, assign_flash(socket, :info, l("Request ignored"))}
    else
      e ->
        error(e, l("There was an error when trying to ignore the request"))
    end
  end

  def handle_event("accept", %{"user_id" => user_id} = _params, socket) do
    # debug(socket)

    with {:ok, _follow} <-
           Bonfire.Social.Graph.Follows.accept_from(user_id,
             current_user: current_user_required!(socket)
           ) do
      {:noreply, socket}
    else
      e ->
        error(e, l("There was an error when trying to accept the request"))
    end
  end

  def handle_event("load_more", %{"context" => tab} = params, socket) do
    # a group's page has the group as `category` and no `user`
    user = e(assigns(socket), :user, nil) || e(assigns(socket), :category, nil)
    current_user = current_user(socket)

    cond do
      is_nil(user) ->
        {:noreply, assign_flash(socket, :error, l("User not found"))}

      # a group's followers are its roster, which not everyone may see (`Categories.roster_audience/1`): the page does not offer this to them, and an event sent by hand gets nothing either
      maybe_apply(Bonfire.Classify.Categories, :roster_visible?, [user, current_user],
        fallback_return: true
      ) == false and tab == "followers" and e(user, :type, nil) == :group ->
        {:noreply, assign_flash(socket, :error, l("Could not load more"))}

      true ->
        pagination = input_to_atoms(params)

        try do
          # Load just the next page of results
          new_data =
            case tab do
              "followed" ->
                Bonfire.Social.Graph.Follows.list_followed(
                  user,
                  exclude_object_types: [Bonfire.Tag.Hashtag],
                  pagination: pagination,
                  current_user: current_user
                )

              "followers" ->
                Bonfire.Social.Graph.Follows.list_followers(
                  user,
                  pagination: pagination,
                  current_user: current_user
                )

              _ ->
                %{edges: [], page_info: %{}}
            end

          {:noreply,
           socket
           |> assign(
             feed: e(assigns(socket), :feed, []) ++ e(new_data, :edges, []),
             page_info: e(new_data, :page_info, []),
             previous_page_info: e(assigns(socket), :page_info, nil),
             loading: false
           )}
        rescue
          error ->
            error(error, "Failed to load more #{tab}")
            {:noreply, assign_flash(socket, :error, l("Could not load more"))}
        end
    end
  end

  def handle_event("preload_more", %{"context" => _tab} = params, socket) do
    # Same as load_more but for infinite scroll preloading
    handle_event("load_more", params, socket)
  end

  def update_many(assigns_sockets, opts \\ []) do
    {first_assigns, _socket} = List.first(assigns_sockets)

    update_many_async(
      assigns_sockets,
      update_many_opts(
        opts ++
          [
            id:
              e(first_assigns, :user, :character, :username, nil) ||
                e(first_assigns, :feed_name, nil) || e(first_assigns, :feed_id, nil) ||
                e(first_assigns, :thread_id, nil) || id(first_assigns)
          ]
      )
    )
  end

  def update_many_opts(opts \\ []) do
    opts ++
      [
        skip_if_set: :my_follow,
        assigns_to_params_fn: &assigns_to_params/1,
        preload_fn: &do_preload/3
      ]
  end

  defp assigns_to_params(assigns) do
    object = e(assigns, :object, nil)

    %{
      component_id: assigns.id,
      object: object,
      object_id: e(assigns, :object_id, nil) || uid(object),
      previous_value: e(assigns, :my_follow, nil),
      # the caller's tooltip, kept unless following is disabled (see `do_preload/3`)
      title: e(assigns, :title, nil)
    }
  end

  defp do_preload(list_of_components, list_of_ids, current_user) do
    my_follows =
      if current_user,
        do:
          Bonfire.Social.Graph.Follows.get!(current_user, List.wrap(list_of_ids),
            preload: false,
            skip_boundary_check: true
          )
          |> Map.new(fn l -> {e(l, :edge, :object_id, nil), true} end),
        else: %{}

    debug(my_follows, "my_follows")

    followed_ids = Map.keys(my_follows)

    remaining_ids =
      Enum.reject(list_of_ids, &(&1 in followed_ids))
      |> debug("remaining_ids")

    my_requests =
      if current_user,
        do:
          Bonfire.Social.Graph.Follows.requested_ids(current_user, remaining_ids)
          |> Map.new(&{&1, true}),
        else: %{}

    debug(my_requests, "my_requests")

    list_of_components
    |> Map.new(fn component ->
      # disabled when we can't federate a follow to this target given the current federation
      # mode — covers disabled/manual AND allowlist-only (a remote actor that isn't allowlisted).
      # See bonfire-app#647. Degrades to allowed when the federate extension is off.
      disable? =
        !maybe_apply(
          Bonfire.Federate.ActivityPub,
          :interaction_allowed?,
          # NOTE: opts MUST be a wrapped list — `[a, b, key: val]` would make the 3rd arg the
          # tuple `{:key, val}`, not opts, so interaction_allowed?/3's `is_list(opts)` guard fails
          # and it crashes (then `fallback_return: true` silently re-enables the button — #647).
          [current_user, component.object, [skip_block_check: true]],
          fallback_return: true
        )
        |> debug("disable follow?")

      {component.component_id,
       %{
         my_follow:
           if(Map.get(my_requests, component.object_id), do: :requested) ||
             Map.get(my_follows, component.object_id) || component.previous_value || false,
         disabled: disable?,
         title:
           if(disable?,
             do:
               l(
                 "You can't interact with this user due to this instance's current federation settings."
               ),
             else: component[:title]
           )
         # ghosted?: ghosted?,
         # ghosted_instance_wide?: ghosted_instance_wide?,
         # silenced?: silenced?,
         # silenced_instance_wide?: silenced_instance_wide?
       }}
    end)
  end

  def load_network("followed" = tab, user, params, socket) do
    user = user || e(assigns(socket), :user, nil)
    current_user = current_user(socket)

    pagination =
      Bonfire.UI.Common.LiveHandlers.unwrap_namespaced_params(
        params,
        "Bonfire.Social.Graph.Follows"
      )

    requested =
      if id(user) == id(current_user), do: list_requested(current_user, pagination), else: []

    #  TODO: use FeedLoader
    followed =
      Bonfire.Social.Graph.Follows.list_followed(
        user,
        exclude_object_types: [Bonfire.Tag.Hashtag],
        pagination: pagination,
        current_user: current_user
      )
      |> debug("followed_listed")

    [
      loading: false,
      selected_tab: tab,
      back: "/@#{e(user, :character, :username, nil)}",
      feed: requested ++ e(followed, :edges, []),
      page_info: e(followed, :page_info, []),
      previous_page_info: e(assigns(socket), :page_info, nil)
    ]
  end

  def load_network("followers" = tab, user, params, socket) do
    user = user || e(assigns(socket), :user, nil)
    current_user = current_user(socket)

    pagination =
      Bonfire.UI.Common.LiveHandlers.unwrap_namespaced_params(
        params,
        "Bonfire.Social.Graph.Follows"
      )

    requests =
      if id(user) == id(current_user), do: list_requests(current_user, pagination), else: []

    #  TODO: use FeedLoader
    followers =
      Bonfire.Social.Graph.Follows.list_followers(user,
        pagination: pagination,
        current_user: current_user
      )
      |> debug("followers_listed")

    [
      loading: false,
      selected_tab: tab,
      back: "/@#{e(user, :character, :username, nil)}",
      feed: requests ++ e(followers, :edges, []),
      page_info: e(followers, :page_info, []),
      previous_page_info: e(assigns(socket), :page_info, nil)
    ]
  end

  def load_network(tab, user, params, socket) when tab in ["members"] do
    user = user || e(assigns(socket), :user, nil)
    current_user = current_user(socket)

    pagination =
      Bonfire.UI.Common.LiveHandlers.unwrap_namespaced_params(
        params,
        "Bonfire.Social.Graph.Follows"
      )

    requests =
      if id(user) == id(current_user), do: list_requests(current_user, pagination), else: []

    #  TODO: use FeedLoader
    followers =
      Bonfire.Social.Graph.Follows.list_followers(
        user,
        pagination: pagination,
        current_user: current_user
      )
      |> debug("followers in feeed")

    [
      loading: false,
      back: "/&#{e(user, :character, :username, nil)}",
      selected_tab: tab,
      feed: requests ++ e(followers, :edges, []),
      page_info: e(followers, :page_info, []),
      previous_page_info: e(assigns(socket), :page_info, nil)
    ]
  end

  def load_network("requested" = tab, _user, params, socket) do
    current_user = current_user(socket)
    requested = list_requested(current_user, input_to_atoms(params))

    [
      loading: false,
      selected_tab: tab,
      back: "/@#{e(current_user, :character, :username, nil)}",
      feed: requested
      # TODO: pagination
      # page_info: e(requested, :page_info, [])
    ]
  end

  def load_network("requests" = tab, _user, params, socket) do
    current_user = current_user(socket)
    requests = list_requests(current_user, input_to_atoms(params))

    [
      loading: false,
      back: "/@#{e(current_user, :character, :username, nil)}",
      selected_tab: tab,
      feed: requests
      # page_info: e(requested, :page_info, [])
    ]
  end

  def list_requested(current_user, pagination) do
    # TODO: apply boundaries to Requests and then be able to view someone's requests/requested that involve me
    # TODO: pagination
    # user,
    Utils.maybe_apply(
      Bonfire.Social.Requests,
      :list_my_requested,
      [pagination: pagination, current_user: current_user, type: Bonfire.Data.Social.Follow],
      fallback_return: []
    )
    |> debug("requested")
  end

  def list_requests(current_user, pagination) do
    # TODO: apply boundaries to Requests and then be able to view someone's requests/requested that involve me
    # TODO: pagination
    # user,
    Utils.maybe_apply(
      Bonfire.Social.Requests,
      :list_my_requesters,
      [pagination: pagination, current_user: current_user],
      fallback_return: []
    )
    |> debug("requests")
  end

  # what the button shows after following: following someone remote, or who reviews their followers, is a request until they accept it
  defp followed_or_requested(followed),
    do: if(is_struct(followed, Bonfire.Data.Social.Request), do: :requested, else: true)

  # a group's topics are offered after its own follow or unfollow (`Bonfire.Classify.Web.GroupTopicsPickerLive`), when the button knows its object is a group
  defp maybe_offer_group_topics(socket, user, object, mode) do
    if e(object, :type, nil) == :group do
      maybe_apply(
        Bonfire.Classify.Web.GroupTopicsPickerLive,
        :open,
        [user, object, mode, Bonfire.UI.Common.ReusableModalLive.modal_id(assigns(socket))],
        fallback_return: nil
      )
    end
  end

  # defp current_request_status(request_id, current_user) do
  #   Bonfire.Social.Requests.list_by_ids([request_id], current_user: current_user)
  #   |> List.first()
  #   |> Bonfire.Social.Requests.review_status() || :unavailable
  # end
end
