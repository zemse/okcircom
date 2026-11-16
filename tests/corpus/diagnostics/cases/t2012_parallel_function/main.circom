pragma circom 2.2.3;
function f(a) { return a; }
template T() {
    signal input x;
    var v = parallel f();
}
component main = T();
