pragma circom 2.2.3;
function F() {
    return _;
}
template T() {
    signal input x;
    var k = F();
}
component main = T();
