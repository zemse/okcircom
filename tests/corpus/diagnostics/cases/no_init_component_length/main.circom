pragma circom 2.2.3;
template A() { signal input x; }
template T() {
    signal input a;
    signal output c;
    component k = A();
    var arr[k];
    c <== a;
}
component main = T();
