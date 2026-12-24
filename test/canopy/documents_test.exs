defmodule Canopy.DocumentsTest do
  # not async: its first tests met "Database busy" while the run starts up
  use Canopy.DataCase, async: false

  import Canopy.Fixtures

  alias Canopy.Documents
  alias Canopy.Documents.Store

  @png File.read!(Path.expand("../support/files/red.png", __DIR__))
  @md_path Path.expand("../support/files/report.md", __DIR__)

  describe "create/1" do
    test "stores bytes from a binary and derives kind, size, and sha" do
      user = user_fixture()

      {:ok, doc} =
        Documents.create(%{
          filename: "shot.png",
          mime: "image/png",
          source: {:binary, @png},
          user_id: user.id
        })

      assert doc.kind == "image"
      assert doc.byte_size == byte_size(@png)
      assert doc.sha256 == Base.encode16(:crypto.hash(:sha256, @png), case: :lower)
      assert String.starts_with?(doc.id, "doc_")
      assert Store.exists?(doc.id)
      assert {:ok, @png} = Documents.read(doc)
    end

    test "copies bytes from a path and keeps the source" do
      agent = agent_fixture()

      {:ok, doc} =
        Documents.create(%{filename: "report.md", source: {:path, @md_path}, agent_id: agent.id})

      assert doc.kind == "text"
      assert doc.mime == "text/markdown"
      assert File.exists?(@md_path)
      assert {:ok, text, total} = Documents.read_text(doc)
      assert text =~ "PELICAN-42"
      assert total == String.length(File.read!(@md_path))
    end

    test "sniffs the type when the client sends a generic one" do
      {:ok, doc} =
        Documents.create(%{
          filename: "blob",
          mime: "application/octet-stream",
          source: {:binary, @png},
          user_id: user_fixture().id
        })

      assert doc.mime == "image/png"
      assert doc.kind == "image"
    end

    test "treats unknown UTF-8 as text and binary junk as other" do
      {:ok, text} =
        Documents.create(%{
          filename: "notes",
          source: {:binary, "plain words"},
          user_id: user_fixture().id
        })

      assert text.mime == "text/plain"
      assert text.kind == "text"

      {:ok, bin} =
        Documents.create(%{
          filename: "dump.bin",
          source: {:binary, <<0, 1, 2, 255>>},
          user_id: user_fixture().id
        })

      assert bin.mime == "application/octet-stream"
      assert bin.kind == "other"
    end

    test "sanitises filenames" do
      {:ok, doc} =
        Documents.create(%{
          filename: "../../etc/pass\nwd.txt",
          source: {:binary, "x"},
          user_id: user_fixture().id
        })

      assert doc.filename == "passwd.txt"
      assert Documents.safe_filename("") == "file"
      assert Documents.safe_filename(nil) == "file"
      assert Documents.safe_filename(".hidden") == "hidden"
      assert Documents.safe_filename("C:\\shots\\one.png") == "one.png"
    end

    test "rejects files over the limit without writing anything" do
      big = :binary.copy("a", Documents.max_bytes() + 1)

      assert {:error, :too_large} =
               Documents.create(%{
                 filename: "big.txt",
                 source: {:binary, big},
                 user_id: user_fixture().id
               })

      assert Documents.count() == 0
    end

    test "requires exactly one uploader" do
      assert {:error, %Ecto.Changeset{} = changeset} =
               Documents.create(%{filename: "a.txt", source: {:binary, "a"}})

      assert "exactly one of agent_id or user_id must be set" in errors_on(changeset).user_id
      assert Documents.count() == 0
    end

    test "a missing source path is unreadable" do
      assert {:error, :unreadable} =
               Documents.create(%{
                 filename: "gone",
                 source: {:path, "/nope/gone"},
                 user_id: user_fixture().id
               })
    end
  end

  describe "preview_text/2" do
    defp text_doc(content) do
      {:ok, doc} =
        Documents.create(%{
          filename: "a.log",
          mime: "text/plain",
          source: {:binary, content},
          user_id: user_fixture().id
        })

      doc
    end

    test "counts lines and returns the whole of a short file" do
      assert {:ok, "a\nb\n", %{lines: 2, size: 4, truncated: false}} =
               Documents.preview_text(text_doc("a\nb\n"))

      assert {:ok, "a\nb", %{lines: 2, truncated: false}} =
               Documents.preview_text(text_doc("a\nb"))
    end

    test "cuts at the line limit and at the byte limit, on line boundaries" do
      doc = text_doc("1\n2\n3\n4\n")

      assert {:ok, "1\n2\n", %{lines: 4, truncated: :lines}} =
               Documents.preview_text(doc, max_lines: 2)

      assert {:ok, "1\n2\n", %{lines: 4, size: 8, shown_bytes: 4, truncated: :bytes}} =
               Documents.preview_text(doc, max_bytes: 5)

      assert {:ok, "1\n2\n3\n4\n", %{truncated: false}} =
               Documents.preview_text(doc, max_lines: 4)

      assert {:ok, "1\n2\n3\n4\n", %{truncated: false}} =
               Documents.preview_text(doc, max_lines: :infinity)
    end

    test "a file past the byte limit is read only so far, and its lines still counted" do
      line = String.duplicate("x", 99) <> "\n"
      doc = text_doc(String.duplicate(line, 3_000) <> "tail")

      assert {:ok, text, %{lines: 3_001, size: 300_004, truncated: :bytes}} =
               Documents.preview_text(doc, max_bytes: 1_000)

      assert text == String.duplicate(line, 10)
    end

    test "a single long line is cut at a character boundary" do
      doc = text_doc(String.duplicate("é", 10))

      assert {:ok, text, %{lines: 1, truncated: :bytes}} =
               Documents.preview_text(doc, max_bytes: 5)

      assert text == "éé"
    end

    test "invalid UTF-8 is replaced and other kinds are refused" do
      assert {:ok, text, _} = Documents.preview_text(text_doc("ok " <> <<0xFF>> <> "\n"))
      assert String.valid?(text)

      {:ok, png} =
        Documents.create(%{
          filename: "a.png",
          mime: "image/png",
          source: {:binary, @png},
          user_id: user_fixture().id
        })

      assert Documents.preview_text(png) == {:error, :not_text}
    end

    test "another kind reads as text only when it is valid UTF-8" do
      create = fn name, bytes ->
        {:ok, doc} =
          Documents.create(%{
            filename: name,
            source: {:binary, bytes},
            user_id: user_fixture().id
          })

        doc
      end

      ts = create.("retry.ts", "export const n: number = 1;\n")
      assert ts.kind == "other"
      assert {:ok, "export const n: number = 1;\n", %{lines: 1}} = Documents.preview_text(ts)

      video = create.("clip.ts", <<0x47, 0x40, 0x11, 0x10, 0xFF, 0xFE, 0x00>>)
      assert Documents.preview_text(video) == {:error, :not_text}
    end

    test "a missing file is an error, not a crash" do
      doc = text_doc("gone\n")
      :ok = Canopy.Documents.Store.delete(doc.id)
      assert {:error, :enoent} = Documents.preview_text(doc)
    end

    test "line_count/1 and take_lines/2" do
      assert Documents.line_count("") == 0
      assert Documents.line_count("a") == 1
      assert Documents.line_count("a\n") == 1
      assert Documents.line_count("a\n\nb") == 3
      assert Documents.take_lines("a\nb\nc", 2) == "a\nb\n"
      assert Documents.take_lines("a\nb", 5) == "a\nb"
      assert Documents.take_lines("a\nb", :infinity) == "a\nb"
    end
  end

  describe "list/1 and delete/1" do
    test "filters by search and kind, newest first" do
      user = user_fixture()

      {:ok, a} =
        Documents.create(%{filename: "alpha.md", source: {:binary, "a"}, user_id: user.id})

      {:ok, b} =
        Documents.create(%{filename: "beta.png", source: {:binary, @png}, user_id: user.id})

      assert Enum.map(Documents.list(), & &1.id) == [b.id, a.id]
      assert Enum.map(Documents.list(search: "alph"), & &1.id) == [a.id]
      assert Enum.map(Documents.list(kind: "image"), & &1.id) == [b.id]
      assert Documents.list(search: "%") == []
    end

    test "delete removes the row and the bytes and broadcasts" do
      Documents.subscribe()

      {:ok, doc} =
        Documents.create(%{filename: "x.txt", source: {:binary, "x"}, user_id: user_fixture().id})

      assert {:ok, _} = Documents.delete(doc)
      refute Store.exists?(doc.id)
      assert Documents.get(doc.id) == nil
      assert_receive {:document_deleted, id, []}
      assert id == doc.id
    end
  end

  describe "helpers" do
    test "size_label" do
      assert Documents.size_label(512) == "512 B"
      assert Documents.size_label(12 * 1024) == "12 KB"
      assert Documents.size_label(3_500_000) == "3.3 MB"
    end

    test "prompt_mime sends text as text/plain" do
      assert Documents.prompt_mime(%Documents.Document{kind: "text", mime: "text/markdown"}) ==
               "text/plain"

      assert Documents.prompt_mime(%Documents.Document{kind: "image", mime: "image/png"}) ==
               "image/png"
    end

    test "data_url and url_path" do
      {:ok, doc} =
        Documents.create(%{
          filename: "a b.md",
          source: {:binary, "hi"},
          user_id: user_fixture().id
        })

      assert {:ok, "data:text/plain;base64,aGk="} = Documents.data_url(doc)
      assert Documents.url_path(doc) == "/files/#{doc.id}/a%20b.md"
    end

    test "materialize copies into the repository workspace once" do
      repo = repository_fixture()

      {:ok, doc} =
        Documents.create(%{filename: "r.md", source: {:binary, "hi"}, user_id: user_fixture().id})

      assert {:ok, path} = Documents.materialize(doc, repo.path)
      assert path == Path.join(repo.path, Documents.materialized_relative_path(doc))
      assert File.read!(path) == "hi"
      assert {:ok, ^path} = Documents.materialize(doc, repo.path)
    end
  end

  describe "prompt_plan/1" do
    test "parts for small images and text, paths otherwise, three parts at most" do
      doc = fn kind, size -> %Documents.Document{id: kind, kind: kind, byte_size: size} end

      plan =
        Documents.prompt_plan([
          doc.("image", 100),
          doc.("text", 100),
          doc.("pdf", 100),
          doc.("image", 6 * 1024 * 1024),
          doc.("text", 65 * 1024),
          doc.("text", 10),
          doc.("image", 10)
        ])

      assert Enum.map(plan, fn {d, mode} -> {d.kind, mode} end) == [
               {"image", :part},
               {"text", :part},
               {"pdf", :path},
               {"image", :path},
               {"text", :path},
               {"text", :part},
               {"image", :path}
             ]
    end
  end
end
