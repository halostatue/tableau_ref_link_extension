# credo:disable-for-this-file Credo.Check.Refactor.Nesting
# credo:disable-for-this-file Credo.Check.Warning.UnsafeToAtom
defmodule TableauRefLinkExtension.FixtureBuilder do
  @moduledoc false

  # This is a near copy of the tableau.build mix task because there's no programmatic way
  # of doing this.

  alias Tableau.Graph.Nodable

  def build(opts \\ []) do
    Application.ensure_all_started([:telemetry, :tableau])

    for {app, _, _} <- Application.loaded_applications() do
      :code.ensure_modules_loaded(Application.spec(app, :modules))
    end

    mods =
      :code.all_available()
      |> Task.async_stream(fn {mod, _, _} -> Module.concat([to_string(mod)]) end)
      |> Stream.map(fn {:ok, mod} -> mod end)
      |> Enum.to_list()

    {:ok, config} = Tableau.Config.get()
    config = struct!(config, opts)
    token = %{site: %{config: config}, graph: Graph.new(), extensions: %{}}

    token =
      mods
      |> extensions_for(:pre_build)
      |> run_extensions(:pre_build, token)

    token =
      mods
      |> extensions_for(:pre_render)
      |> run_extensions(:pre_render, token)

    graph = Tableau.Graph.insert(token.graph, mods)

    pages =
      for page <- Graph.vertices(graph), {:ok, :page} == Nodable.type(page) do
        {page, Map.new(Nodable.opts(page) || [])}
      end

    token = put_in(token.site[:pages], Enum.map(pages, fn {_mod, page} -> page end))

    pages =
      pages
      |> Task.async_stream(fn {mod, page} ->
        try do
          content = Tableau.Document.render(graph, mod, token, page)
          permalink = Nodable.permalink(mod)

          Map.merge(page, %{body: content, permalink: permalink})
        rescue
          exception ->
            reraise Tableau.BuildException, [page: page, exception: exception], __STACKTRACE__
        end
      end)
      |> Stream.map(fn
        {:ok, result} -> result
        {:exit, {exception, stacktrace}} -> reraise exception, stacktrace
      end)
      |> Enum.to_list()

    token = put_in(token.site[:pages], pages)

    token =
      mods
      |> extensions_for(:pre_write)
      |> run_extensions(:pre_write, token)

    out = config.out_dir
    File.mkdir_p!(out)

    for %{body: body, permalink: permalink} <- token.site[:pages] do
      file_path = build_file_path(out, permalink)
      File.mkdir_p!(Path.dirname(file_path))
      File.write!(file_path, body)
    end

    if File.exists?(config.include_dir) do
      File.cp_r!(config.include_dir, out)
    end

    mods
    |> extensions_for(:post_write)
    |> run_extensions(:post_write, token)
  end

  @file_extensions [".html"]
  defp build_file_path(out, permalink) do
    if Path.extname(permalink) in @file_extensions do
      Path.join(out, permalink)
    else
      Path.join([out, permalink, "index.html"])
    end
  end

  defp validate_config(module, raw_config) do
    if function_exported?(module, :config, 1) do
      module.config(raw_config)
    else
      {:ok, raw_config}
    end
  end

  defp extensions_for(modules, type) do
    extensions =
      for mod <- modules, Code.ensure_loaded?(mod), function_exported?(mod, type, 1) do
        mod
      end

    Enum.sort_by(extensions, & &1.__tableau_extension_priority__())
  end

  defp run_extensions(extensions, type, token) do
    for module <- extensions, reduce: token do
      token ->
        raw_config =
          Map.merge(
            %{enabled: Tableau.Extension.enabled?(module)},
            :tableau
            |> Application.get_env(module, %{})
            |> Map.new()
          )

        if raw_config[:enabled] do
          {:ok, config} = validate_config(module, raw_config)

          {:ok, key} = Tableau.Extension.key(module)

          token = put_in(token.extensions[key], %{config: config})

          case apply(module, type, [token]) do
            {:ok, token} ->
              token

            :error ->
              token
          end
        else
          token
        end
    end
  end
end
