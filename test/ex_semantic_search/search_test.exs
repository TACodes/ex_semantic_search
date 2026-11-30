defmodule ExSemanticSearch.SearchTest do
  use ExSemanticSearch.DataCase

  alias ExSemanticSearch.{Search, Store}

  @contract """
  # Supply Agreement

  ## Term and Termination

  This Agreement starts on the Effective Date and continues for an initial term of five years.
  It renews automatically unless either party gives notice twelve months before expiry.

  ## Payment

  The buyer pays each invoice within forty-five days of receipt.

  ## Insurance

  The supplier maintains product liability insurance with a reputable carrier.
  """

  @recipes """
  # Recipes

  Knead the dough for ten minutes, then let it rise in a warm place until doubled.
  Bake the bread at 220 degrees until the crust is golden.
  """

  setup do
    ExSemanticSearch.Cache.invalidate_all()
    {:ok, contract} = Store.ingest_document("Supply Agreement", @contract, tags: ["contracts"])
    {:ok, recipes} = Store.ingest_document("Recipes", @recipes, tags: ["home"])
    %{contract: contract, recipes: recipes}
  end

  describe "search/2" do
    test "finds the passage that answers a question", %{contract: contract} do
      %{results: [top | _], reranked: true} = Search.search("How long does the contract last?")

      assert top.document_id == contract.id
      assert top.chunk_text =~ "initial term of five years"
      assert top.heading == "Supply Agreement › Term and Termination"
      assert top.relevance in [:strong, :possible]
      assert is_float(top.probability)
    end

    test "labels unrelated results as weak" do
      %{results: results} = Search.search("When does the payment for invoices fall due?")
      recipe = Enum.find(results, &(&1.document_title == "Recipes"))

      assert recipe == nil or recipe.relevance == :weak
    end

    test "orders results by reranker score" do
      %{results: results} = Search.search("insurance requirements")
      scores = Enum.map(results, & &1.score)

      assert scores == Enum.sort(scores, :desc)
    end

    test "returns no results for an empty library" do
      Repo.delete_all(ExSemanticSearch.Schemas.Document)
      ExSemanticSearch.Cache.invalidate_all()

      assert %{results: []} = Search.search("anything")
    end

    test "filters by document", %{recipes: recipes} do
      %{results: results} = Search.search("contract termination", document_ids: [recipes.id])
      assert results != []
      assert Enum.all?(results, &(&1.document_id == recipes.id))
    end

    test "filters by tag", %{contract: contract} do
      %{results: results} = Search.search("bread", tags: ["contracts"])
      assert Enum.all?(results, &(&1.document_id == contract.id))
    end

    test "limits chunks per document" do
      %{results: results} = Search.search("agreement", per_document_limit: 1)

      counts = Enum.frequencies_by(results, & &1.document_id)
      assert Enum.all?(counts, fn {_id, n} -> n == 1 end)
    end

    test "can run without the reranker" do
      %{results: [top | _], reranked: false} = Search.search("bread baking", rerank: false)

      assert top.document_title == "Recipes"
      assert top.score == nil and top.relevance == nil
    end

    test "keyword-only search matches words even when not all of them occur" do
      %{results: results} =
        Search.search("invoice deadline xylophone", mode: :keyword, rerank: false)

      assert Enum.any?(results, &(&1.chunk_text =~ "invoice"))
    end

    test "a lower-case \"or\" in a question is a word, not search syntax" do
      %{results: results} =
        Search.search("Does the buyer pay invoices late or early?", mode: :keyword, rerank: false)

      assert Enum.any?(results, &(&1.chunk_text =~ "pays each invoice"))
    end

    test "upper-case OR combines alternatives" do
      %{results: results} = Search.search("xylophone OR insurance", mode: :keyword, rerank: false)
      assert Enum.any?(results, &(&1.chunk_text =~ "liability insurance"))
    end

    test "search syntax is taken literally" do
      %{results: results} =
        Search.search(~s("initial term" -bread), mode: :keyword, rerank: false)

      assert [%{chunk_text: text}] = results
      assert text =~ "initial term"
    end

    test "caches results until a document changes" do
      first = Search.search("insurance")
      assert Search.search("insurance").results == first.results

      {:ok, _} = Store.ingest_document("Insurance policy", "Insurance covers fire and theft.")
      refute Search.search("insurance").results == first.results
    end
  end

  describe "hybrid_search/2" do
    test "returns the result list, optionally with surrounding chunks" do
      results = Search.hybrid_search("payment of invoices", expand_context: true)

      assert results != []
      assert Enum.all?(results, &is_list(&1.context_chunks))
    end
  end

  describe "highlight/2" do
    test "marks the query's words, including other forms of them" do
      %{results: results} = Search.search("renew the agreement automatically")
      top = hd(results)

      segments = Search.highlight([top], "renewal")[top.id]
      assert {:mark, "renews"} in segments
      assert Enum.map_join(segments, &elem(&1, 1)) == top.chunk_text
    end

    test "keeps markup in document text as plain text" do
      {:ok, doc} = Store.ingest_document("Markup", "<script>alert('x')</script> payment terms")

      [chunk] =
        Repo.all(from c in ExSemanticSearch.Schemas.Chunk, where: c.document_id == ^doc.id)

      segments = Search.highlight([chunk], "payment")[chunk.id]
      assert Enum.map_join(segments, &elem(&1, 1)) == chunk.chunk_text
    end
  end

  describe "neighbors/1" do
    test "returns the chunks before and after" do
      text = Enum.map_join(1..80, " ", &"Sentence #{&1} describes clause #{&1} of the agreement.")
      {:ok, doc} = Store.ingest_document("Long", text)

      middle = %{document_id: doc.id, chunk_index: 1}
      assert [%{chunk_index: 0}, %{chunk_index: 2}] = Search.neighbors(middle)
      assert [%{chunk_index: 1}] = Search.neighbors(%{middle | chunk_index: 0})
    end
  end
end
