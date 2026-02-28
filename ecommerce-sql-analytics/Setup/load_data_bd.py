# %%
import pandas as pd
from sqlalchemy import create_engine, text
import os

#  %%
__path__ = os.path.dirname(os.path.abspath(__file__)) + "/data/raw"
for file in os.listdir(__path__):
    if file.endswith(".csv"):
        print(file)
# %%
try:
    engine = create_engine(
        "postgresql://postgres:1234@localhost:5432/sql_pratica")

    with engine.connect() as conn:
        result = conn.execute(text("SELECT current_database();"))
        print(result.fetchone())

except Exception as e:
    print(f"Erro ao conectar: {e}")

# %%
# Carrega os dados do arquivo CSV para um DataFrame do Pandas
for file in os.listdir(__path__):
    if file.endswith(".csv"):
        df = pd.read_csv(__path__ + "/" + file)
        name = file.split(".")[0]
        df.to_sql(
            name=name,
            con=engine,
            schema="olist",
            if_exists="replace",   # cria automaticamente
            index=False
        )


# %%

# %%
