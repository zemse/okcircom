pragma circom 2.2.3;

// Independent multi-signal alias clusters, so O1 equality simplification
// has several clusters to schedule across its worker threads.
template AliasChain(n) {
    signal input x[n];
    signal first[n];
    signal second[n];
    signal third[n];
    signal output y[n];
    for (var i = 0; i < n; i++) {
        first[i] <== x[i];
        second[i] <== first[i];
        third[i] <== second[i];
        y[i] <== third[i] * third[i];
    }
}

component main = AliasChain(16);
