pragma circom 2.2.3;
template T() {
    signal input a;
    assert(0 == 1);
}
template M() {
    signal input a;
    var x[3];
    x = [1, 2];
    component t = T();
    t.a <== a;
}
component main = M();
