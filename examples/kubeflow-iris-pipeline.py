from kfp import dsl, compiler
from kfp.dsl import Input, Output, Dataset, Model, Metrics

BASE = "registry.access.redhat.com/ubi9/python-311:latest"

@dsl.component(base_image=BASE, packages_to_install=["scikit-learn==1.5.2", "pandas==2.2.3"])
def load_data(dataset: Output[Dataset]):
    """Load the Iris dataset into a CSV artifact."""
    import pandas as pd
    from sklearn.datasets import load_iris
    load_iris(as_frame=True).frame.to_csv(dataset.path, index=False)

@dsl.component(base_image=BASE, packages_to_install=["scikit-learn==1.5.2", "pandas==2.2.3"])
def preprocess(dataset: Input[Dataset], train: Output[Dataset], test: Output[Dataset], test_size: float = 0.2):
    """Stratified train/test split."""
    import pandas as pd
    from sklearn.model_selection import train_test_split
    df = pd.read_csv(dataset.path)
    tr, te = train_test_split(df, test_size=test_size, random_state=42, stratify=df["target"])
    tr.to_csv(train.path, index=False)
    te.to_csv(test.path, index=False)

@dsl.component(base_image=BASE, packages_to_install=["scikit-learn==1.5.2", "pandas==2.2.3", "joblib"])
def train_model(train: Input[Dataset], model: Output[Model], n_estimators: int = 100):
    """Train a RandomForest classifier and save it as a Model artifact."""
    import pandas as pd, joblib
    from sklearn.ensemble import RandomForestClassifier
    df = pd.read_csv(train.path)
    X, y = df.drop(columns=["target"]), df["target"]
    clf = RandomForestClassifier(n_estimators=n_estimators, random_state=42).fit(X, y)
    joblib.dump(clf, model.path)
    model.metadata["framework"] = "scikit-learn"
    model.metadata["algorithm"] = "RandomForestClassifier"

@dsl.component(base_image=BASE, packages_to_install=["scikit-learn==1.5.2", "pandas==2.2.3", "joblib"])
def evaluate(test: Input[Dataset], model: Input[Model], metrics: Output[Metrics]) -> float:
    """Evaluate the model, logging accuracy + macro-F1 as pipeline Metrics."""
    import pandas as pd, joblib
    from sklearn.metrics import accuracy_score, f1_score
    df = pd.read_csv(test.path)
    X, y = df.drop(columns=["target"]), df["target"]
    pred = joblib.load(model.path).predict(X)
    acc = float(accuracy_score(y, pred))
    metrics.log_metric("accuracy", acc)
    metrics.log_metric("f1_macro", float(f1_score(y, pred, average="macro")))
    return acc

@dsl.pipeline(name="iris-train-eval", description="Load Iris, split, train a RandomForest, and evaluate it.")
def iris_pipeline(test_size: float = 0.2, n_estimators: int = 100):
    d = load_data()
    p = preprocess(dataset=d.outputs["dataset"], test_size=test_size)
    m = train_model(train=p.outputs["train"], n_estimators=n_estimators)
    evaluate(test=p.outputs["test"], model=m.outputs["model"])

if __name__ == "__main__":
    compiler.Compiler().compile(iris_pipeline, "/tmp/iris_pipeline.yaml")
