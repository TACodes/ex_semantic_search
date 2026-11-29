# Adds three short sample documents for trying the app out. Runs as part of
# `mix setup` / `mix ecto.reset`, but only when asked, so your real library
# isn't mixed with samples:
#
#     SEED_SAMPLES=true mix run priv/repo/seeds.exs
#
# Seeds are idempotent — they skip if documents already exist.

alias ExSemanticSearch.Store

if System.get_env("SEED_SAMPLES") not in ~w(true 1) do
  IO.puts("Skipping sample documents (set SEED_SAMPLES=true to add them).")
else
  if Store.list_documents() == [] do
    IO.puts("Seeding sample documents...")

    Store.ingest_document("Introduction to Machine Learning", """
    Machine learning is a subset of artificial intelligence that focuses on building systems
    that learn from data. Unlike traditional programming where rules are explicitly coded,
    machine learning algorithms identify patterns in data and make decisions with minimal
    human intervention.

    There are three main types of machine learning: supervised learning, unsupervised learning,
    and reinforcement learning. Supervised learning uses labeled training data to learn a mapping
    from inputs to outputs. Unsupervised learning finds hidden patterns in data without labels.
    Reinforcement learning trains agents to make sequences of decisions by rewarding desired behaviors.

    Common applications include image recognition, natural language processing, recommendation systems,
    fraud detection, and autonomous vehicles. The field has seen rapid advancement due to increases
    in computing power, availability of large datasets, and algorithmic improvements.
    """)

    Store.ingest_document("The History of the Internet", """
    The Internet began as ARPANET in the late 1960s, a project funded by the U.S. Department of
    Defense. Its original purpose was to enable communication between research institutions and
    to create a network that could survive partial outages.

    In 1983, ARPANET adopted TCP/IP, the protocol suite that still underpins the modern Internet.
    This was a pivotal moment that allowed different networks to interconnect. Tim Berners-Lee
    invented the World Wide Web in 1989 at CERN, introducing HTML, URLs, and HTTP — the
    foundations of web browsing as we know it.

    The 1990s saw explosive growth with the introduction of web browsers like Mosaic and Netscape.
    E-commerce emerged with companies like Amazon and eBay. The dot-com bubble of the late 1990s
    led to a market correction, but the surviving companies went on to reshape global commerce,
    communication, and culture.
    """)

    Store.ingest_document("Basics of Nutrition", """
    Nutrition is the science of how food affects health. A balanced diet provides the body with
    essential nutrients: carbohydrates, proteins, fats, vitamins, minerals, and water. Each
    plays a distinct role in maintaining bodily functions.

    Carbohydrates are the body's primary energy source. They are found in grains, fruits,
    vegetables, and legumes. Proteins are essential for building and repairing tissues and are
    found in meat, fish, dairy, and plant sources like beans and tofu. Fats provide concentrated
    energy and support cell growth, and are found in oils, nuts, and fatty fish.

    Micronutrients — vitamins and minerals — are needed in smaller amounts but are critical for
    immune function, bone health, and energy metabolism. A varied diet rich in whole foods
    typically provides adequate micronutrients without supplementation.
    """)

    IO.puts("Seeded #{length(Store.list_documents())} documents.")
  else
    IO.puts("Documents already exist, skipping seed.")
  end
end
